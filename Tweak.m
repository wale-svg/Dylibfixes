// RbxBoost v8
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
    // --- engine's built-in dynamic resolution scaling (DRS): renders the 3D scene smaller, UI stays sharp ---
    {"EnableAutomaticDRS", 0},
    {"AutomaticDRS", 0},
    {"DebugDisableDRS", 0},                       // keep 0
    {"AutomaticDRSPlaceDenyListEnabled", 0},      // 0 = ignore the per-game "no DRS" list
    {"AutomaticDRSUseStricterTickTarget", 0},
    {"AutomaticDRSUseStricterTickTargetForUserCap", 0},
    {"AutomaticDRSScaleUpCooldownMs", 2},         // default 1000
    {"AutomaticDRSGpuTimeValidityWindowFrames", 2}, // default 100
    {"DRSUseAreaScaleDirectly", 0},
    {"DebugAutomaticDRSAreaScaleOverrideTenths", 2}, // fixed DRS area scale (default -1 = off)
    // --- resolution upscaling (RU) and fixed pixel budget ---
    {"RUUserScalePreference", 0},
    {"DebugRUScaleOverridePercent", 2},
    {"RenderLoadExperimentalUpscalers", 0},
    {"DebugDynamicRenderKiloPixels", 2},          // fixed render-target pixel budget (default -1 = off)
    // --- frame-rate manager: auto-quality chases a frame-time target ---
    {"FRMUseConstantFrameTimeTarget", 0},
    {"FRMConstantFrameTimeTargetMs", 2},          // default 0
    {"FRMConstantFrameTimeTargetMsStatic", 2},    // default 0
    {"FRMUseSteppedFrameTimeTarget", 0},
    {"FRMUseStaticTargetModes", 0},
    {"FRMSteppedTargetFloorMs", 2},               // default 34
    {"FRMSteppedTargetEndpointMs", 2},            // default 19
    {"GraphicsOptimizationModeMVPExposureEnrollment", 0},
    {"GraphicsOptimizationModeFRMFrameRateTarget", 2},   // default 60
    // --- quality / distance / extras ---
    {"DebugFRMQualityLevelOverride", 2},
    {"DebugForceMSAASamples", 2},                 // 0 = auto
    {"FRMFinalDistanceMaxStuds", 2},              // default 9999999
    {"FRMMaxGrassDistance", 2},                   // default 290
    {"FRMMinGrassDistance", 2},                   // default 100
    {"FRMUseParticleCountBudget", 0},
    {"FRMDisableCloudsAtLowQL", 0},
    {"RenderConstantFogAtLowQL", 0},
    {"RenderShadowResolutionScaling", 0},
    {"DebugSyntheticLodDistanceScale", 2},        // default 700
    {"FRMSlimLodBias", 0},                        // needs the three thresholds below to mean anything
    {"FRMSlimLodBiasDrawCallThreshold", 2},
    {"FRMSlimLodBiasTriangleThreshold", 2},
    {"FRMSlimLodBiasRecoveryPercent", 2},
    // --- textures ---
    {"DebugTextureManagerSkipMips", 2},           // skip the biggest mip(s): 1 = half-size textures
    {"DebugAdditionalNumberOfMipsToSkipForNonAlbedoTextures", 2}, // default 1
    {"RenderTextureTotalBudgetMB", 2},            // default 1024
    {"RenderTextureLoadingMaxMB", 2},             // default 256
    {"RenderTextureProcessingBudgetMilliseconds", 2}, // per-frame upload budget, default 4
    {"RenderTextureOrphanBudgetMB", 2},           // default 64 (cache of unused textures)
    {"RenderTextureOrphanMaxBudgetMB", 2},        // default 64
    // --- meshes ---
    {"DebugRenderMeshesBudgetMb", 2},             // mesh memory budget override in MB (default 0 = off)
    {"DebugRenderMeshLodBudgetOverride", 2},
    {"RenderMeshMaxBudget", 2},                   // default 322122547 (bytes)
    // --- hitch reducers / misc ---
    {"GraphicsMetalNoShaderRelease", 0},          // keep compiled shaders alive instead of releasing them
    {"GraphicsMetalMTShaderLoading", 0},          // compile shaders on worker threads (default off)
    {"GraphicsMetalMTShaderLoadingThreadCount", 2}, // default 8
    {"PerformanceControlComputePrimaryCapTargetFps", 0}, // keep any battery/thermal FPS cap off
    {"MetalDrawableCountOverride", 2},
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

// ---------- Render-pipeline monitor + optional shader archive ----------
// Evidence from RobloxLib 2.748: the engine creates render pipelines only through
//   -[MTLDevice newRenderPipelineStateWithDescriptor:error:]
// so that is the one method hooked.
//  * Monitor (always on): times every pipeline creation and logs the slow ones, so we can see whether shader
//    compiling really causes your dips. Costs almost nothing.
//  * Archive (experimental, off by default; add the line ShaderCache=1 to rbx_flags.txt): tries to save compiled
//    pipelines to Documents/rbx_shadercache.metallib. In the v6 test, packing the whole archive failed because some
//    Roblox shaders target iOS 11 and use aliases, so each pipeline is first test-packed alone and only the
//    ones that pack are kept.
typedef id (*RbxCreateFn)(id, SEL, MTLRenderPipelineDescriptor *, NSError **);
typedef id (*RbxCreateOptFn)(id, SEL, MTLRenderPipelineDescriptor *, MTLPipelineOption,
                             MTLAutoreleasedRenderPipelineReflection *, NSError **);

static IMP gCreateIMP, gCreateOptIMP;
static SEL gCreateSEL, gCreateOptSEL;
static BOOL gArchiveMode;
static id<MTLDevice> gDevice;
static id<MTLBinaryArchive> gArchive;
static dispatch_queue_t gCacheQ;
static NSURL *gCacheURL;
static BOOL gCacheDirty;
static int gSeen, gHits, gMisses, gAddFail, gPackable, gUnpackable, gSlowCount, gSlowLogged, gSaveFails;
static double gTotalMs, gSlowMs;
static NSObject *gStatsToken;
static dispatch_source_t gTimer;

static NSString *guardPath(void) { return docsPath(@"rbx_cache_guard.txt"); }

// Crash-loop safety net for archive mode: a marker file exists while the app is in the foreground and is removed
// when it goes to the background. If it is still there at launch, the last session ended abnormally.
static BOOL setupSessionGuard(void) {
    BOOL died = [NSFileManager.defaultManager fileExistsAtPath:guardPath()];
    [@"session in progress" writeToFile:guardPath() atomically:YES encoding:NSUTF8StringEncoding error:nil];
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
        [@"session in progress" writeToFile:guardPath() atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }];
    [nc addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
        [NSFileManager.defaultManager removeItemAtPath:guardPath() error:nil];
    }];
    return died;
}

// Archive mode is OFF unless rbx_flags.txt has a line ShaderCache=1.
static BOOL archiveRequested(void) {
    NSString *s = [NSString stringWithContentsOfFile:docsPath(@"rbx_flags.txt") encoding:NSUTF8StringEncoding error:nil];
    NSCharacterSet *junk = [NSCharacterSet characterSetWithCharactersInString:@" \t\r\uFEFF"];
    for (NSString *raw in [s componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        NSString *line = [raw componentsSeparatedByString:@"#"].firstObject ?: @"";
        line = [[line componentsSeparatedByCharactersInSet:junk] componentsJoinedByString:@""].lowercaseString;
        if ([line isEqualToString:@"shadercache=1"]) return YES;
    }
    return NO;
}

static NSString *errText(NSError *e) {
    return e ? [NSString stringWithFormat:@"%@ (code %ld)", e.localizedDescription, (long)e.code] : @"no error object";
}

static unsigned long long fileSize(NSURL *u) {
    NSDictionary *a = [NSFileManager.defaultManager attributesOfItemAtPath:u.path error:nil];
    return a ? [a[NSFileSize] unsignedLongLongValue] : 0;
}

static void ensureArchive(id<MTLDevice> dev) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gDevice = dev;
        NSFileManager *fm = NSFileManager.defaultManager;
        MTLBinaryArchiveDescriptor *d = [[MTLBinaryArchiveDescriptor alloc] init];
        NSError *e = nil;
        id<MTLBinaryArchive> a = nil;
        BOOL hadFile = [fm fileExistsAtPath:gCacheURL.path];
        if (hadFile) {
            d.url = gCacheURL;
            a = [dev newBinaryArchiveWithDescriptor:d error:&e];
            if (!a) {
                logLine([@"shader archive: could not load saved file, starting fresh: " stringByAppendingString:errText(e)]);
                [fm removeItemAtURL:gCacheURL error:nil];
            }
        }
        if (!a) { e = nil; d.url = nil; a = [dev newBinaryArchiveWithDescriptor:d error:&e]; }
        gArchive = a;
        logLine(a ? [NSString stringWithFormat:@"shader archive: ready (%@)", (hadFile && a) ? @"loaded saved file" : @"new"]
                  : [@"shader archive: unavailable: " stringByAppendingString:errText(e)]);
    });
}

static void saveArchive(void) { // runs on gCacheQ
    if (!gArchive || !gCacheDirty || gSaveFails >= 3) return;
    gCacheDirty = NO;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *tmp = [NSURL fileURLWithPath:docsPath(@"rbx_shadercache_new.metallib")];
    [fm removeItemAtURL:tmp error:nil];
    NSError *e = nil;
    BOOL ok = [gArchive serializeToURL:tmp error:&e];
    unsigned long long tmpSize = fileSize(tmp);
    logLine([NSString stringWithFormat:@"shader archive: serialize %s, %llu bytes (%d packable pipelines kept)",
             ok ? "ok" : "FAILED", tmpSize, gPackable]);
    if (!ok || tmpSize == 0) {
        logLine([@"shader archive: not saving: " stringByAppendingString:errText(e)]);
        [fm removeItemAtURL:tmp error:nil];
        if (++gSaveFails >= 3) logLine(@"shader archive: giving up on saving after 3 failures this session");
        else gCacheDirty = YES;
        return;
    }
    gSaveFails = 0;
    NSError *me = nil;
    BOOL moved;
    if ([fm fileExistsAtPath:gCacheURL.path]) {
        NSURL *result = nil;
        moved = [fm replaceItemAtURL:gCacheURL withItemAtURL:tmp backupItemName:nil options:0 resultingItemURL:&result error:&me];
    } else {
        moved = [fm moveItemAtURL:tmp toURL:gCacheURL error:&me];
    }
    logLine([NSString stringWithFormat:@"shader archive: %s, saved file is now %llu bytes%@",
             moved ? "replaced saved file" : "could not move temp file into place", fileSize(gCacheURL),
             moved ? @"" : [@" | " stringByAppendingString:errText(me)]]);
    if (!moved) gCacheDirty = YES;
}

// Test-pack the pipeline alone first; only pipelines that pack are added to the real archive.
static void enqueueAdd(MTLRenderPipelineDescriptor *d) {
    dispatch_async(gCacheQ, ^{
        if (!gArchive || !gDevice) return;
        NSFileManager *fm = NSFileManager.defaultManager;
        NSError *e = nil;
        MTLRenderPipelineDescriptor *pd = [d copy];
        pd.binaryArchives = nil;
        id<MTLBinaryArchive> probe = [gDevice newBinaryArchiveWithDescriptor:[[MTLBinaryArchiveDescriptor alloc] init] error:&e];
        NSURL *pu = [NSURL fileURLWithPath:docsPath(@"rbx_probe.metallib")];
        BOOL ok = probe && [probe addRenderPipelineFunctionsWithDescriptor:pd error:&e] && [probe serializeToURL:pu error:&e];
        [fm removeItemAtURL:pu error:nil];
        if (!ok) {
            gUnpackable++;
            if (gUnpackable <= 3) logLine([@"shader archive: a pipeline cannot be packed, skipped: " stringByAppendingString:errText(e)]);
            return;
        }
        e = nil;
        if ([gArchive addRenderPipelineFunctionsWithDescriptor:d error:&e]) { gPackable++; gCacheDirty = YES; }
        else {
            gAddFail++;
            if (gAddFail <= 3) logLine([@"shader archive: add failed: " stringByAppendingString:errText(e)]);
        }
    });
}

static void recordTiming(int n, double ms) {
    @synchronized (gStatsToken) {
        gTotalMs += ms;
        if (ms >= 5.0) {
            gSlowCount++; gSlowMs += ms;
            if (gSlowLogged < 40) {
                gSlowLogged++;
                logLine([NSString stringWithFormat:@"slow pipeline #%d: %.1f ms", n, ms]);
            }
        }
    }
}

static void installPipelineHook(void) {
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (!dev) { logLine(@"pipeline monitor: no Metal device, not installing"); return; }
    Class c = object_getClass(dev);
    logLine([NSString stringWithFormat:@"pipeline monitor: device class %s, archive mode %s", class_getName(c), gArchiveMode ? "ON" : "off"]);

    gStatsToken = [[NSObject alloc] init];
    gCacheURL = [NSURL fileURLWithPath:docsPath(@"rbx_shadercache.metallib")];
    gCacheQ = dispatch_queue_create("rbxboost.pipelines",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_BACKGROUND, 0));

    gCreateSEL    = @selector(newRenderPipelineStateWithDescriptor:error:);
    gCreateOptSEL = @selector(newRenderPipelineStateWithDescriptor:options:reflection:error:);
    Method m1 = class_getInstanceMethod(c, gCreateSEL);
    Method m2 = class_getInstanceMethod(c, gCreateOptSEL);
    if (!m1 || !m2) { logLine(@"pipeline monitor: device class lacks the pipeline methods, not installing"); return; }
    gCreateIMP    = method_getImplementation(m1);
    gCreateOptIMP = method_getImplementation(m2);

    IMP hook = imp_implementationWithBlock(^id(id self_, MTLRenderPipelineDescriptor *desc, NSError **err) {
        int n = __atomic_add_fetch(&gSeen, 1, __ATOMIC_RELAXED);
        CFTimeInterval t0 = CACurrentMediaTime();
        id ps = nil;
        MTLRenderPipelineDescriptor *d2 = nil;
        if (gArchiveMode) ensureArchive(self_);
        if (gArchiveMode && gArchive) {
            d2 = [desc copy];
            d2.binaryArchives = @[gArchive];
            NSError *missErr = nil;
            ps = ((RbxCreateOptFn)gCreateOptIMP)(self_, gCreateOptSEL, d2, MTLPipelineOptionFailOnBinaryArchiveMiss, NULL, &missErr);
            if (ps) { if (err) *err = nil; __atomic_add_fetch(&gHits, 1, __ATOMIC_RELAXED); }
            else __atomic_add_fetch(&gMisses, 1, __ATOMIC_RELAXED);
        }
        if (!ps) {
            ps = ((RbxCreateFn)gCreateIMP)(self_, gCreateSEL, d2 ?: desc, err);
            if (d2 && ps) enqueueAdd(d2);
        }
        recordTiming(n, (CACurrentMediaTime() - t0) * 1000.0);
        return ps;
    });
    class_replaceMethod(c, gCreateSEL, hook, method_getTypeEncoding(m1));
    logLine(@"pipeline monitor: hook installed on newRenderPipelineStateWithDescriptor:error:");

    // Every 30 s: log a status line when something changed; in archive mode also save to disk.
    gTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gCacheQ);
    dispatch_source_set_timer(gTimer, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC), 30 * NSEC_PER_SEC, 3 * NSEC_PER_SEC);
    dispatch_source_set_event_handler(gTimer, ^{
        static int lastSeen = -1;
        int seen; double total, slowMs; int slow;
        @synchronized (gStatsToken) { seen = gSeen; total = gTotalMs; slow = gSlowCount; slowMs = gSlowMs; }
        if (seen != lastSeen) {
            lastSeen = seen;
            NSMutableString *m = [NSMutableString stringWithFormat:
                @"pipeline monitor: %d created, %.0f ms total creating them, %d slow (>=5 ms) totaling %.0f ms",
                seen, total, slow, slowMs];
            if (gArchiveMode)
                [m appendFormat:@" | archive: %d hits, %d misses, %d packable, %d unpackable, %d add failures",
                    gHits, gMisses, gPackable, gUnpackable, gAddFail];
            logLine(m);
        }
        if (gArchiveMode) saveArchive();
    });
    dispatch_resume(gTimer);

    if (gArchiveMode) { // also save when the app goes to the background
        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:nil
            usingBlock:^(NSNotification *n) {
                UIBackgroundTaskIdentifier bg = [UIApplication.sharedApplication beginBackgroundTaskWithExpirationHandler:^{}];
                dispatch_async(gCacheQ, ^{
                    saveArchive();
                    if (bg != UIBackgroundTaskInvalid) [UIApplication.sharedApplication endBackgroundTask:bg];
                });
            }];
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
    logLine([NSString stringWithFormat:@"loaded (RbxBoost v8), scale=%.2f", gScale]);
    gArchiveMode = archiveRequested();
    if (gArchiveMode && setupSessionGuard()) {
        logLine(@"shader archive: skipped this launch because the last session did not end cleanly (it will try again next launch)");
        gArchiveMode = NO;
    }
    installPipelineHook();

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
