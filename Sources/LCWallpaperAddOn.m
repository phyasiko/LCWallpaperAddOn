//
//  LCWallpaperAddOn
//  Standalone home-screen wallpaper module for LiveContainer nightly.
//  Install at: Documents/Tweaks/UIAddOns/LCWallpaperAddOn.dylib, then restart LiveContainer.
//
//  * Wallpaper is installed as LCAppGrid.collection.backgroundView, so it fills the grid
//    and stays fixed behind the icons while they scroll. No dependency on LCGridLayout-slim.
//  * One settings entry is inserted into the native SwiftUI Settings > Interface section
//    by subclassing the backing UICollectionViewDataSource / Delegate. No entry is
//    registered with LCUITweakHelper (i.e. no second entry in Add-Ons).
//

#import <UIKit/UIKit.h>
#import <PhotosUI/PhotosUI.h>
#import <CoreImage/CoreImage.h>
#import <objc/runtime.h>
#import <math.h>
#import <string.h>

#pragma mark - Preferences

static NSString *const LCWPrefEnabled = @"LCWallpaper.enabled";
static NSString *const LCWPrefBlur    = @"LCWallpaper.blur";      // 0..1
static NSString *const LCWPrefDarken  = @"LCWallpaper.darken";    // 0..1
static NSString *const LCWChangeNote  = @"LCWallpaperDidChangeNotification";

static NSInteger gLCWRevision = 1;

// Import ordering: the token is read/written only on the main thread; encoding
// and writing run on a dedicated serial queue so the latest selection wins.
static NSUInteger gLCWImportToken = 0;
static dispatch_queue_t LCWImportQueue(void) {
    static dispatch_queue_t q = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ q = dispatch_queue_create("LCWallpaper.import", DISPATCH_QUEUE_SERIAL); });
    return q;
}

static NSUserDefaults *LCWDefaults(void) { return NSUserDefaults.standardUserDefaults; }

static BOOL LCWEnabled(void) {
    id n = [LCWDefaults() objectForKey:LCWPrefEnabled];
    return n ? [n boolValue] : NO;
}

static CGFloat LCWNumber(NSString *key, CGFloat fallback) {
    id n = [LCWDefaults() objectForKey:key];
    return [n isKindOfClass:NSNumber.class] ? (CGFloat)[n doubleValue] : fallback;
}

static NSString *LCWWallpaperDirectory(void) {
    static NSString *dir = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *base = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
        dir = [base stringByAppendingPathComponent:@"LCWallpaper"];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    });
    return dir;
}

static NSString *LCWWallpaperFile(void) {
    return [LCWWallpaperDirectory() stringByAppendingPathComponent:@"wallpaper.jpg"];
}

static BOOL LCWHasWallpaperFile(void) {
    return [[NSFileManager defaultManager] fileExistsAtPath:LCWWallpaperFile()];
}

static void LCWNotifyChanged(void) {
    void (^post)(void) = ^{
        gLCWRevision++;
        [NSNotificationCenter.defaultCenter postNotificationName:LCWChangeNote object:nil];
    };
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), post);
        return;
    }
    post();
}

// Cache the decoded wallpaper image so slider changes do not re-read wallpaper.jpg
// on the main thread. The signature is the file's mtime + size; callers that write
// the file also call LCWWallpaperImageInvalidate().
static UIImage *gLCWWallpaperImage = nil;
static NSDate *gLCWWallpaperMTime = nil;
static unsigned long long gLCWWallpaperSize = 0;
static void LCWBlurCacheClear(void);

static void LCWWallpaperImageInvalidate(void) {
    gLCWWallpaperImage = nil;
    gLCWWallpaperMTime = nil;
    gLCWWallpaperSize = 0;
    LCWBlurCacheClear();
}

static UIImage *LCWWallpaperImage(void) {
    if (!LCWEnabled()) {
        LCWWallpaperImageInvalidate();
        return nil;
    }
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:LCWWallpaperFile() error:nil];
    if (!attrs) {
        LCWWallpaperImageInvalidate();
        return nil;
    }
    NSDate *mtime = attrs[NSFileModificationDate];
    unsigned long long size = [attrs[NSFileSize] unsignedLongLongValue];
    if (gLCWWallpaperImage &&
        size == gLCWWallpaperSize &&
        (mtime == gLCWWallpaperMTime || [mtime isEqualToDate:gLCWWallpaperMTime])) {
        return gLCWWallpaperImage;
    }
    UIImage *img = [UIImage imageWithContentsOfFile:LCWWallpaperFile()];
    gLCWWallpaperImage = img;
    gLCWWallpaperMTime = img ? mtime : nil;
    gLCWWallpaperSize = img ? size : 0;
    return img;
}

// Weak reference to the surface that actually displays the wallpaper, used by
// the settings preview to match the real home-window aspect ratio (iPad rotation
// and Split View change it dynamically) and to calibrate blur in screen points.
static __weak UICollectionView *gLCWAppGridCollection = nil;

static UIWindow *LCWForegroundKeyWindow(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class] ||
            scene.activationState != UISceneActivationStateForegroundActive) continue;
        UIWindowScene *ws = (UIWindowScene *)scene;
        if (ws.keyWindow) return ws.keyWindow;
        for (UIWindow *candidate in ws.windows) {
            if (candidate.isKeyWindow) return candidate;
        }
    }
    return nil;
}

static CGSize LCWBlurReferenceViewport(void) {
    UICollectionView *cv = gLCWAppGridCollection;
    if (cv) {
        CGRect b = cv.bounds;
        if (b.size.width > 1.0 && b.size.height > 1.0) return b.size;
    }
    UIWindow *win = LCWForegroundKeyWindow();
    if (win) {
        CGRect b = win.bounds;
        if (b.size.width > 1.0 && b.size.height > 1.0) return b.size;
    }
    return UIScreen.mainScreen.bounds.size;
}

// The wallpaper is a static image behind the app grid, so blur is rendered
// directly into a derived UIImage with Core Image (native, public API). Both
// the home screen and the settings preview display the exact same blurred
// image, avoiding UIVisualEffectView's host-dependent effect settling on
// UICollectionView.backgroundView (where a paused animator can be committed to
// full blur regardless of fractionComplete).
static const CGFloat kLCWBlurDownscale = 0.35;
// Hard ceiling for the base bitmap. A 48 MP photo at 0.35x would still be
// ~3.5 MP, so every slider tick would resample and output 10x more pixels
// than an ordinary screenshot; high-resolution sources are scaled down
// further so render cost and memory stay identical for every wallpaper.
// Sigma is calibrated from base pixels per screen point, so blur strength
// on screen is unchanged.
static const double kLCWBlurBasePixelBudget = 512000.0;
// 100% = 30 pt Gaussian sigma on the home screen, matching the strong end of
// Apple's system material / UIImage+ImageEffects blur (20-30 pt). Expressed in
// screen points so the intensity is identical on any wallpaper resolution,
// device, rotation or iPad Split View.
static const CGFloat kLCWBlurMaxSigmaPt = 30.0;
// Upper bound for the actual Gaussian sigma on the working mip level. Large
// radii are rendered on a smaller level, so light blur does not run a very
// wide kernel on the full base bitmap. Overshoot is handled by the next mip
// level instead of a bigger kernel.
static const CGFloat kLCWBlurMaxWorkSigma = 4.0;
static const NSUInteger kLCWBlurCacheLimit = 3;
static const NSUInteger kLCWBlurMipLevels = 6;

// Materialized, un-padded mip pyramid for one wallpaper. It depends only on
// the wallpaper itself (never on viewport or blur strength), so rotation and
// Split View never invalidate it. Per-strength edge extension happens on the
// chosen small level instead of inflating every cached level.
@interface LCWBlurMip : NSObject
@property(nonatomic, strong) UIImage *source;
@property(nonatomic, strong) NSArray<UIImage *> *levels;
@property(nonatomic, assign) CGSize baseSize;
@end

@implementation LCWBlurMip
@end

static dispatch_queue_t LCWBlurQueue(void) {
    static dispatch_queue_t q = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // Rendering is coalesced to at most one job, so user-initiated QoS keeps
        // the slider responsive without creating a backlog.
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
        q = dispatch_queue_create("LCWallpaper.blur", attr);
    });
    return q;
}

// Bumped whenever the wallpaper or cache is invalidated. Any render that was
// already in flight carries its generation and refuses to write stale results
// back into the new generation's base / derived caches.
static volatile NSUInteger gLCWBlurGeneration = 1;

// Physically correct blur is a convolution in linear light, not in gamma-encoded
// sRGB. A linear sRGB working space plus 32-bit float intermediates avoids the
// dark halo, muted highlights and 8-bit banding that naive sRGB blurs produce at
// high-contrast edges. Output is converted back to the source color space.
static CIContext *LCWBlurCIContext(void) {
    static CIContext *ctx = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        CGColorSpaceRef linear = CGColorSpaceCreateWithName(kCGColorSpaceLinearSRGB);
        NSMutableDictionary *opts = [NSMutableDictionary dictionary];
        if (linear) {
            opts[kCIContextWorkingColorSpace] = (__bridge id)linear;
            CGColorSpaceRelease(linear);
        }
        // Half-float intermediates halve the memory bandwidth of the linear
        // pipeline compared with 32-bit float while differing from it by at
        // most 1 LSB after the RGBA8 output conversion (verified).
        opts[kCIContextWorkingFormat] = @(kCIFormatRGBAh);
        // Each blur strength builds a fresh CIImage chain, so CI's intermediate
        // texture cache never hits and only holds GPU memory.
        opts[kCIContextCacheIntermediates] = @NO;
        ctx = [CIContext contextWithOptions:opts];
    });
    return ctx;
}

static NSMutableDictionary<NSString *, UIImage *> *gLCWBlurCache = nil;
static NSMutableArray<NSString *> *gLCWBlurCacheOrder = nil;
// Full-resolution EXIF normalization + Lanczos downscaling is identical for
// every blur strength; compute it once per wallpaper and reuse it as the base
// for all Gaussian passes.
static UIImage *gLCWBlurBaseImage = nil;
static UIImage *gLCWBlurBaseSource = nil;
static LCWBlurMip *gLCWBlurMip = nil;
static UIImage *gLCWBlurPendingSource = nil;
static CGSize gLCWBlurPendingViewport;

static id LCWBlurLock(void) {
    static id lock = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSObject new]; });
    return lock;
}

static void LCWBlurCacheInit(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gLCWBlurCache = [NSMutableDictionary dictionary];
        gLCWBlurCacheOrder = [NSMutableArray array];
        [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidReceiveMemoryWarningNotification
                                                        object:nil
                                                         queue:NSOperationQueue.mainQueue
                                                    usingBlock:^(NSNotification *note) {
            LCWBlurCacheClear();
        }];
    });
}

static void LCWBlurCacheClear(void) {
    @synchronized(LCWBlurLock()) {
        LCWBlurCacheInit();
        [gLCWBlurCache removeAllObjects];
        [gLCWBlurCacheOrder removeAllObjects];
        gLCWBlurBaseImage = nil;
        gLCWBlurBaseSource = nil;
        gLCWBlurMip = nil;
        gLCWBlurPendingSource = nil;
        gLCWBlurPendingViewport = CGSizeZero;
        __atomic_add_fetch(&gLCWBlurGeneration, 1, __ATOMIC_RELAXED);
    }
}

// LRU: a cache hit refreshes recency, so the 3 resident derived images are the
// 3 most recently used strengths rather than the 3 oldest ones.
static UIImage *LCWBlurCacheGet(NSString *key) {
    @synchronized(LCWBlurLock()) {
        LCWBlurCacheInit();
        UIImage *image = gLCWBlurCache[key];
        if (image) {
            [gLCWBlurCacheOrder removeObject:key];
            [gLCWBlurCacheOrder addObject:key];
        }
        return image;
    }
}

static void LCWBlurCachePut(NSString *key, UIImage *image) {
    if (!image) return;
    @synchronized(LCWBlurLock()) {
        LCWBlurCacheInit();
        if (gLCWBlurCache[key]) return;
        if (gLCWBlurCache.count >= kLCWBlurCacheLimit && gLCWBlurCacheOrder.count > 0) {
            NSString *oldest = gLCWBlurCacheOrder.firstObject;
            [gLCWBlurCacheOrder removeObjectAtIndex:0];
            [gLCWBlurCache removeObjectForKey:oldest];
        }
        gLCWBlurCache[key] = image;
        [gLCWBlurCacheOrder addObject:key];
    }
}

static NSString *LCWBlurKey(UIImage *image, CGFloat blur) {
    return [NSString stringWithFormat:@"%p-%ld", image, (long)lround(blur * 100.0)];
}

// Core Image extents are in pixels, while UIImage.size is in points. Keep the
// whole blur pipeline in pixels so sigma calibration never depends on scale.
static CGSize LCWPixelSize(UIImage *image) {
    CGImageRef cg = image.CGImage;
    return cg ? CGSizeMake((CGFloat)CGImageGetWidth(cg), (CGFloat)CGImageGetHeight(cg)) : CGSizeZero;
}

// Normalize EXIF orientation into CIImage so the whole pipeline stays in Core
// Image (no UIKit intermediate bitmap, no extra CGImage round-trip).
static CIImage *LCWOrientedCIImage(UIImage *image) {
    CIImage *ci = [[CIImage alloc] initWithCGImage:image.CGImage];
    if (!ci) return nil;
    CGSize size = ci.extent.size;
    CGAffineTransform t = CGAffineTransformIdentity;
    switch (image.imageOrientation) {
        case UIImageOrientationDown:
        case UIImageOrientationDownMirrored:
            t = CGAffineTransformTranslate(CGAffineTransformMakeRotation((CGFloat)M_PI), size.width, size.height);
            break;
        case UIImageOrientationLeft:
        case UIImageOrientationLeftMirrored:
            t = CGAffineTransformTranslate(CGAffineTransformMakeRotation((CGFloat)M_PI_2), 0.0, size.height);
            break;
        case UIImageOrientationRight:
        case UIImageOrientationRightMirrored:
            t = CGAffineTransformTranslate(CGAffineTransformMakeRotation((CGFloat)-M_PI_2), size.width, 0.0);
            break;
        default:
            break;
    }
    switch (image.imageOrientation) {
        case UIImageOrientationUpMirrored:
        case UIImageOrientationDownMirrored:
            t = CGAffineTransformScale(t, -1.0, 1.0);
            break;
        case UIImageOrientationLeftMirrored:
        case UIImageOrientationRightMirrored:
            t = CGAffineTransformScale(t, 1.0, -1.0);
            break;
        default:
            break;
    }
    CIImage *out = CGAffineTransformIsIdentity(t) ? ci : [ci imageByApplyingTransform:t];
    CGRect e = out.extent;
    if (e.origin.x != 0.0 || e.origin.y != 0.0) {
        out = [out imageByApplyingTransform:CGAffineTransformMakeTranslation(-e.origin.x, -e.origin.y)];
    }
    return [out imageByCroppingToRect:CGRectMake(0.0, 0.0,
                                                 MAX(1.0, round(e.size.width)),
                                                 MAX(1.0, round(e.size.height)))];
}

// Returns `image` extended by `pad` pixels on every side with a mirror
// reflection across each edge. Two reasons this is preferred over flat
// clamping: (1) CILanczosScaleTransform samples outside its input as
// transparent black, which previously left alpha < 1 along the borders and
// let the sharp original wallpaper bleed through; a mirror-padded input is
// opaque and continuous everywhere. (2) Clamping replicates the border row, so
// a Gaussian kernel spends roughly half its weight on duplicated edge pixels
// and the outermost rows stay visibly sharper than the interior until the blur
// is very strong. A mirrored continuation keeps the local gradient statistics
// at the border equal to the interior, so all four edges blur exactly as much
// as the centre at every strength (verified against a full-resolution
// reference: border rows now match the reference to < 1 LSB).
// The 3x3 tiling is evaluated lazily by Core Image and only the `pad`-wide
// strips around the centre are materialised, so the cost is border-sized.
static CIImage *LCWReflectPaddedImage(CIImage *image, CGFloat pad) {
    if (!image) return nil;
    CGRect e = image.extent;
    if (!(pad > 0.0) || e.size.width <= 0.0 || e.size.height <= 0.0) return image;
    CGFloat x0 = e.origin.x, y0 = e.origin.y, w = e.size.width, h = e.size.height;
    CGRect target = CGRectInset(e, -pad, -pad);
    NSInteger kx = (NSInteger)ceil(pad / w), ky = (NSInteger)ceil(pad / h);
    // Degenerate tiny inputs (e.g. the smallest mip of a panorama) would need
    // dozens of mirrored copies; flat clamping is opaque and seamless there,
    // and at a couple of pixels the difference is invisible.
    if ((2 * kx + 1) * (2 * ky + 1) > 25) {
        return [[image imageByClampingToExtent] imageByCroppingToRect:target];
    }
    CIImage *acc = nil;
    for (NSInteger ty = -ky; ty <= ky; ty++) {
        for (NSInteger tx = -kx; tx <= kx; tx++) {
            CGRect cell = CGRectMake(x0 + tx * w, y0 + ty * h, w, h);
            CGRect tile = CGRectIntersection(cell, target);
            if (CGRectIsEmpty(tile)) continue;
            tile = CGRectIntegral(tile);
            CIImage *piece = image;
            if (tx != 0 || ty != 0) {
                // Mirror every alternate cell across the shared source edge:
                // even k repeats forward (x' = x - k*w), odd k reflects
                // (x' = -x + 2*x0 + (k+1)*w), so arbitrary pad widths stay
                // continuous without duplicating the edge row.
                BOOL flipX = (tx % 2) != 0, flipY = (ty % 2) != 0;
                CGFloat sx = flipX ? -1.0 : 1.0;
                CGFloat sy = flipY ? -1.0 : 1.0;
                CGFloat txv = flipX ? (2.0 * x0 + (CGFloat)(tx + 1) * w) : -(CGFloat)tx * w;
                CGFloat tyv = flipY ? (2.0 * y0 + (CGFloat)(ty + 1) * h) : -(CGFloat)ty * h;
                piece = [image imageByApplyingTransform:CGAffineTransformMake(sx, 0.0, 0.0, sy, txv, tyv)];
            }
            piece = [piece imageByCroppingToRect:tile];
            if (!piece) return nil;
            acc = acc ? [piece imageByCompositingOverImage:acc] : piece;
        }
    }
    return acc;
}

static CGImageRef LCWCreateCGImage(CIImage *image, CGRect extent, CGColorSpaceRef outSpace) {
    CIContext *ctx = LCWBlurCIContext();
    CGColorSpaceRef fallback = NULL;
    // RGBA8 output needs an RGB destination space; a grayscale/CMYK source or
    // an untagged image would otherwise make createCGImage fail and silently
    // drop the blur layer.
    if (!outSpace || CGColorSpaceGetModel(outSpace) != kCGColorSpaceModelRGB) {
        fallback = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        if (!fallback) fallback = CGColorSpaceCreateDeviceRGB();
        outSpace = fallback;
    }
    CGImageRef cg = [ctx createCGImage:[image imageByClampingToExtent] fromRect:extent
                                format:kCIFormatRGBA8 colorSpace:outSpace];
    if (fallback) CGColorSpaceRelease(fallback);
    return cg;
}

static UIImage *LCWBlurBaseImage(UIImage *source, NSUInteger gen) {
    @synchronized(LCWBlurLock()) {
        if (gen != __atomic_load_n(&gLCWBlurGeneration, __ATOMIC_RELAXED)) return nil;
        if (gLCWBlurBaseSource == source && gLCWBlurBaseImage) return gLCWBlurBaseImage;
    }
    CIImage *oriented = LCWOrientedCIImage(source);
    if (!oriented) return nil;
    CGRect baseRect = oriented.extent;
    CGFloat W = baseRect.size.width, H = baseRect.size.height;
    if (W < 1.0 || H < 1.0) return nil;

    // 0.35x is already more than a blurred layer needs; the absolute pixel cap
    // additionally keeps multi-megapixel photos as cheap per frame as a
    // screenshot (a 48 MP photo would otherwise still be ~3.5 MP here).
    CGFloat scale = kLCWBlurDownscale;
    if ((double)W * (double)H * scale * scale > kLCWBlurBasePixelBudget) {
        scale = (CGFloat)sqrt(kLCWBlurBasePixelBudget / ((double)W * (double)H));
    }
    CGSize small = CGSizeMake(MAX(1.0, round(W * scale)), MAX(1.0, round(H * scale)));
    CGFloat sx = small.width / W, sy = small.height / H;
    if (sx <= 0.0 || sy <= 0.0) return nil;

    // Mirror-pad wider than the Lanczos support (3 input pixels / scale) so the
    // resampler never samples transparent pixels; the content stays anchored at
    // the output origin, so the result is exactly small.width x small.height
    // regardless of how Core Image rounds the filter's reported extent.
    CGFloat pad = ceil(3.0 / MAX(1e-4, MIN(sx, sy))) + 2.0;
    CIImage *padded = LCWReflectPaddedImage(oriented, pad);
    if (!padded) return nil;
    CIFilter *scaler = [CIFilter filterWithName:@"CILanczosScaleTransform"];
    [scaler setValue:padded forKey:kCIInputImageKey];
    // inputScale scales vertically; inputAspectRatio is an extra horizontal
    // factor. Exact per-axis ratios keep the whole source extent in the output
    // with no aspect drift and no clamped last row.
    [scaler setValue:@(sy) forKey:kCIInputScaleKey];
    [scaler setValue:@(sx / sy) forKey:kCIInputAspectRatioKey];
    CIImage *scaled = [scaler outputImage];
    if (!scaled) return nil;

    CGImageRef cg = LCWCreateCGImage(scaled, CGRectMake(0.0, 0.0, small.width, small.height),
                                     CGImageGetColorSpace(source.CGImage));
    if (!cg) return nil;
    UIImage *out = [UIImage imageWithCGImage:cg scale:source.scale orientation:UIImageOrientationUp];
    CGImageRelease(cg);
    @synchronized(LCWBlurLock()) {
        if (gen == __atomic_load_n(&gLCWBlurGeneration, __ATOMIC_RELAXED) &&
            (gLCWBlurBaseSource == nil || gLCWBlurBaseSource == source)) {
            gLCWBlurBaseSource = source;
            gLCWBlurBaseImage = out;
        }
    }
    return out;
}

// Build and hold one materialized mip pyramid per wallpaper. Level 0 is the
// existing base image; each following level is a Lanczos halving. No padding is
// baked in, so total pyramid memory is ~1.33x base instead of ~3.5x, and the
// pyramid never needs rebuilding on rotation or Split View changes.
static LCWBlurMip *LCWBlurMipForSource(UIImage *source, UIImage *baseImage, NSUInteger gen) {
    CGSize basePixels = LCWPixelSize(baseImage);
    @synchronized(LCWBlurLock()) {
        if (gen != __atomic_load_n(&gLCWBlurGeneration, __ATOMIC_RELAXED)) return nil;
        LCWBlurMip *m = gLCWBlurMip;
        if (m && m.source == source && m.levels.count == kLCWBlurMipLevels &&
            CGSizeEqualToSize(m.baseSize, basePixels)) return m;
    }
    CGColorSpaceRef space = CGImageGetColorSpace(baseImage.CGImage);
    NSMutableArray<UIImage *> *levels = [NSMutableArray arrayWithCapacity:kLCWBlurMipLevels];
    [levels addObject:baseImage];
    UIImage *prev = baseImage;
    for (NSUInteger i = 1; i < kLCWBlurMipLevels; i++) {
        CGSize prevSize = LCWPixelSize(prev);
        CGSize target = CGSizeMake(MAX(1.0, round(prevSize.width * 0.5)),
                                   MAX(1.0, round(prevSize.height * 0.5)));
        CGFloat sx = target.width / MAX(1.0, prevSize.width);
        CGFloat sy = target.height / MAX(1.0, prevSize.height);
        CGFloat pad = ceil(3.0 / MAX(1e-4, MIN(sx, sy))) + 2.0;
        CIImage *ci = [[CIImage alloc] initWithCGImage:prev.CGImage];
        if (!ci) return nil;
        CIImage *padded = LCWReflectPaddedImage(ci, pad);
        if (!padded) return nil;
        CIFilter *scaler = [CIFilter filterWithName:@"CILanczosScaleTransform"];
        [scaler setValue:padded forKey:kCIInputImageKey];
        [scaler setValue:@(sy) forKey:kCIInputScaleKey];
        [scaler setValue:@(sx / sy) forKey:kCIInputAspectRatioKey];
        CIImage *half = [scaler outputImage];
        if (!half) return nil;
        CGImageRef hcg = LCWCreateCGImage(half, CGRectMake(0.0, 0.0, target.width, target.height), space);
        if (!hcg) return nil;
        UIImage *himg = [UIImage imageWithCGImage:hcg scale:baseImage.scale orientation:UIImageOrientationUp];
        CGImageRelease(hcg);
        [levels addObject:himg];
        prev = himg;
    }
    LCWBlurMip *mip = [LCWBlurMip new];
    mip.source = source;
    mip.levels = levels;
    mip.baseSize = basePixels;
    @synchronized(LCWBlurLock()) {
        if (gen != __atomic_load_n(&gLCWBlurGeneration, __ATOMIC_RELAXED)) return nil;
        gLCWBlurMip = mip;
    }
    return mip;
}

static UIImage *LCWRenderBlurredImage(UIImage *source, CGFloat blur, CGSize viewport, NSUInteger gen) {
    if (!source || blur <= 0.001) return nil;
    NSString *key = LCWBlurKey(source, blur);
    UIImage *hit = LCWBlurCacheGet(key);
    if (hit) return hit;

    UIImage *baseImage = LCWBlurBaseImage(source, gen);
    if (!baseImage) return nil;
    // Express blur in screen points, then convert to base-image pixels so the
    // strength matches Apple's system-material range on any display/split view.
    CGSize basePixels = LCWPixelSize(baseImage);
    CGFloat pxPerPoint = MAX(basePixels.width / MAX(1.0, viewport.width),
                             basePixels.height / MAX(1.0, viewport.height));
    CGFloat maxSigma = kLCWBlurMaxSigmaPt * pxPerPoint;
    CGFloat sigma = MAX(0.0, MIN(1.0, blur)) * maxSigma;
    CGRect baseRect = CGRectMake(0.0, 0.0, basePixels.width, basePixels.height);
    CGColorSpaceRef space = CGImageGetColorSpace(baseImage.CGImage);
    CIImage *blurred = nil;

    NSUInteger steps = 0;
    while (sigma / (CGFloat)(1ULL << steps) > kLCWBlurMaxWorkSigma && steps < 5) steps++;

    if (steps == 0) {
        // Light blur: one small-sigma pass on the base. Mirror padding makes the
        // four edges as soft as the centre instead of leaving a sharper rim;
        // no pyramid lookup and no Lanczos upsample at all.
        CIImage *input = [[CIImage alloc] initWithCGImage:baseImage.CGImage];
        if (!input) return nil;
        CGFloat pad = ceil(3.0 * sigma) + 2.0;
        CIImage *extended = LCWReflectPaddedImage(input, pad);
        if (!extended) return nil;
        blurred = [[extended imageByApplyingGaussianBlurWithSigma:sigma]
                   imageByCroppingToRect:baseRect];
    } else {
        LCWBlurMip *mip = LCWBlurMipForSource(source, baseImage, gen);
        if (!mip) return nil;
        NSUInteger levelIdx = MIN(steps, mip.levels.count - 1);
        CGFloat factor = (CGFloat)(1ULL << levelIdx);
        CGFloat workSigma = sigma / factor;

        CIImage *level = [[CIImage alloc] initWithCGImage:mip.levels[levelIdx].CGImage];
        if (!level) return nil;
        CGRect levelExtent = level.extent;
        // Extend only this small level by a mirrored border wider than the
        // kernel support: the kernel never sees an edge, so no dark or sharp
        // rim appears after cropping back to the level extent.
        CGFloat pad = ceil(3.0 * workSigma) + 2.0;
        CIImage *extended = LCWReflectPaddedImage(level, pad);
        if (!extended) return nil;
        CIImage *work = [extended imageByApplyingGaussianBlurWithSigma:workSigma];
        CIImage *cropped = [work imageByCroppingToRect:levelExtent];

        // One exact Lanczos upsample back to base size: the Gaussian has already
        // removed high frequencies, so a single pass matches a multi-step chain
        // while avoiding intermediate full-size renders on every slider frame.
        // Mirror-pad the level first so Lanczos never samples transparent
        // pixels; CILanczosScaleTransform takes the vertical factor as
        // inputScale and an additional horizontal factor as inputAspectRatio.
        // Cropping at the base origin is exact because scaling keeps content
        // anchored at (0, 0) independent of the rounded filter extent.
        CGFloat upX = basePixels.width / MAX(1.0, levelExtent.size.width);
        CGFloat upY = basePixels.height / MAX(1.0, levelExtent.size.height);
        CGFloat upPad = ceil(3.0 / MAX(1e-4, MIN(upX, upY))) + 2.0;
        CIImage *paddedCrop = LCWReflectPaddedImage(cropped, upPad);
        if (!paddedCrop) return nil;
        CIFilter *scaler = [CIFilter filterWithName:@"CILanczosScaleTransform"];
        [scaler setValue:paddedCrop forKey:kCIInputImageKey];
        [scaler setValue:@(upY) forKey:kCIInputScaleKey];
        [scaler setValue:@(upX / upY) forKey:kCIInputAspectRatioKey];
        CIImage *scaled = [scaler outputImage];
        if (!scaled) return nil;
        blurred = [scaled imageByCroppingToRect:baseRect];
    }
    if (!blurred) return nil;

    CGImageRef cg = LCWCreateCGImage(blurred, baseRect, space);
    if (!cg) return nil;
    UIImage *out = [UIImage imageWithCGImage:cg scale:baseImage.scale orientation:UIImageOrientationUp];
    CGImageRelease(cg);
    if (gen != __atomic_load_n(&gLCWBlurGeneration, __ATOMIC_RELAXED)) return nil;
    LCWBlurCachePut(key, out);
    return out;
}

// Latest-wins coalescing scheduler. A fast slider drag used to enqueue one job
// per UIControlEventValueChanged per view (home screen + preview = two jobs per
// frame), most of which were immediately obsolete. Now there is at most ONE
// in-flight render for the whole module: dragging only overwrites a pending
// value, and the single render serves every waiting view sharing that key.
@interface LCWBlurWait : NSObject
@property(nonatomic, strong) UIImage *source;
@property(nonatomic, assign) CGFloat blur;
@end

@implementation LCWBlurWait
@end

static const char kLCWBlurWaitKey;
static NSHashTable<UIImageView *> *gLCWBlurWaiters = nil;
static CGFloat gLCWBlurPendingBlur = 0.0;
static BOOL gLCWBlurInFlight = NO;

// Caller must hold LCWBlurLock. There is one shared pending job for every
// waiting view, so it may only be cancelled when no remaining waiter still
// wants that exact source and strength. Clearing it unconditionally could
// starve the other view (home screen or preview) when one view hit the cache
// or moved to 0% first.
static void LCWDropPendingIfOrphaned(void) {
    if (!gLCWBlurPendingSource) return;
    for (UIImageView *v in gLCWBlurWaiters) {
        LCWBlurWait *wait = objc_getAssociatedObject(v, &kLCWBlurWaitKey);
        if (wait && wait.source == gLCWBlurPendingSource &&
            lround(wait.blur * 100.0) == lround(gLCWBlurPendingBlur * 100.0)) return;
    }
    gLCWBlurPendingSource = nil;
    gLCWBlurPendingViewport = CGSizeZero;
}

static void LCWSetBlurredImage(UIImageView *view, UIImage *source, CGFloat blur);

// Idempotent warm-up: checks whether the shared base, mip pyramid and the
// currently selected derived image are already cached, and only computes what
// is missing on the background queue.
static void LCWBlurEnsureWarm(UIImage *source, CGFloat blur) {
    if (!source) return;
    @synchronized(LCWBlurLock()) {
        LCWBlurCacheInit();
        if (gLCWBlurBaseSource == source && gLCWBlurBaseImage != nil &&
            gLCWBlurMip != nil && gLCWBlurMip.source == source &&
            CGSizeEqualToSize(gLCWBlurMip.baseSize, LCWPixelSize(gLCWBlurBaseImage)) &&
            (blur <= 0.001 || gLCWBlurCache[LCWBlurKey(source, blur)] != nil)) return;
    }
    CGSize viewport = LCWBlurReferenceViewport();
    NSUInteger gen = __atomic_load_n(&gLCWBlurGeneration, __ATOMIC_RELAXED);
    dispatch_async(LCWBlurQueue(), ^{
        if (gen != __atomic_load_n(&gLCWBlurGeneration, __ATOMIC_RELAXED)) return;
        (void)LCWBlurCIContext();
        UIImage *base = LCWBlurBaseImage(source, gen);
        if (!base) return;
        (void)LCWBlurMipForSource(source, base, gen);
        if (blur > 0.001) (void)LCWRenderBlurredImage(source, blur, viewport, gen);
        // A first gesture almost always starts at 1%; warming that one step
        // makes the very first slider frame a pure cache hit.
        if (blur <= 0.02) (void)LCWRenderBlurredImage(source, 0.01, viewport, gen);
    });
}

// Called once when the dylib loads. If a wallpaper already exists, ensure the
// shared cache is built right away so the first slider drag is never cold.
static void LCWBlurStartupWarm(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!LCWEnabled()) return;
            UIImage *img = LCWWallpaperImage();
            if (!img) return;
            LCWBlurEnsureWarm(img, (CGFloat)LCWNumber(LCWPrefBlur, 0.0));
        });
    });
}

static void LCWBlurSchedule(void) {
    @synchronized(LCWBlurLock()) {
        if (gLCWBlurInFlight || !gLCWBlurPendingSource) return;
        gLCWBlurInFlight = YES;
    }
    dispatch_async(LCWBlurQueue(), ^{
        while (YES) {
            UIImage *src = nil;
            CGFloat value = 0.0;
            CGSize viewport = CGSizeZero;
            NSUInteger gen = 0;
            @synchronized(LCWBlurLock()) {
                src = gLCWBlurPendingSource;
                value = gLCWBlurPendingBlur;
                viewport = gLCWBlurPendingViewport;
                gen = __atomic_load_n(&gLCWBlurGeneration, __ATOMIC_RELAXED);
                gLCWBlurPendingSource = nil;
                if (!src) {
                    gLCWBlurInFlight = NO;
                    return;
                }
            }
            UIImage *out = LCWRenderBlurredImage(src, value, viewport, gen);
            NSArray<UIImageView *> *snapshot = nil;
            @synchronized(LCWBlurLock()) {
                snapshot = gLCWBlurWaiters ? [gLCWBlurWaiters allObjects] : nil;
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                BOOL stale = (gen != __atomic_load_n(&gLCWBlurGeneration, __ATOMIC_RELAXED));
                for (UIImageView *v in snapshot) {
                    LCWBlurWait *wait = objc_getAssociatedObject(v, &kLCWBlurWaitKey);
                    if (!wait || wait.source != src ||
                        lround(wait.blur * 100.0) != lround(value * 100.0)) continue;
                    objc_setAssociatedObject(v, &kLCWBlurWaitKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    @synchronized(LCWBlurLock()) {
                        [gLCWBlurWaiters removeObject:v];
                    }
                    if (stale) {
                        // Cache invalidated mid-render (e.g. memory warning):
                        // request again so this view is not left on an old value.
                        LCWSetBlurredImage(v, wait.source, wait.blur);
                        continue;
                    }
                    if (out && v.image != out) v.image = out;
                }
            });
            @synchronized(LCWBlurLock()) {
                if (!gLCWBlurPendingSource) {
                    gLCWBlurInFlight = NO;
                    return;
                }
            }
        }
    });
}

// Main thread only. Instant on cache hit; otherwise coalesce into a single
// background render so the latest slider value always wins without a backlog.
static void LCWSetBlurredImage(UIImageView *view, UIImage *source, CGFloat blur) {
    CGFloat v = MAX(0.0, MIN(1.0, blur));
    objc_setAssociatedObject(view, &kLCWBlurWaitKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    @synchronized(LCWBlurLock()) {
        [gLCWBlurWaiters removeObject:view];
    }

    if (!source || v <= 0.001) {
        @synchronized(LCWBlurLock()) {
            LCWDropPendingIfOrphaned();
        }
        view.image = nil;
        view.hidden = YES;
        return;
    }
    view.hidden = NO;
    NSString *key = LCWBlurKey(source, v);
    UIImage *cached = LCWBlurCacheGet(key);
    if (cached) {
        @synchronized(LCWBlurLock()) {
            LCWDropPendingIfOrphaned();
        }
        if (view.image != cached) view.image = cached;
        return;
    }

    LCWBlurWait *wait = [LCWBlurWait new];
    wait.source = source;
    wait.blur = v;
    objc_setAssociatedObject(view, &kLCWBlurWaitKey, wait, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    CGSize viewport = LCWBlurReferenceViewport();
    @synchronized(LCWBlurLock()) {
        if (!gLCWBlurWaiters) gLCWBlurWaiters = [NSHashTable weakObjectsHashTable];
        [gLCWBlurWaiters addObject:view];
        gLCWBlurPendingSource = source;
        gLCWBlurPendingBlur = v;
        gLCWBlurPendingViewport = viewport;
    }
    LCWBlurSchedule();
}

// Dimming is a pure black layer's opacity: no bitmap, no Core Image work, no
// background queue. It is inherently linear and instant on every slider frame,
// unlike Gaussian blur which must synthesize a new derived image.
static void LCWApplyDim(UIView *view, CGFloat darken) {
    CGFloat v = MAX(0.0, MIN(1.0, darken));
    view.alpha = v;
    view.hidden = (v <= 0.001);
}

static NSString *LCWLoc(NSString *zhHans, NSString *zhHant, NSString *en) {
    NSString *lang = NSLocale.preferredLanguages.firstObject ?: @"";
    if ([lang hasPrefix:@"zh-Hant"]) return zhHant;
    if ([lang hasPrefix:@"zh"]) return zhHans;
    return en;
}

static NSString *LCWWallpaperTitle(void) {
    return LCWLoc(@"主屏幕壁纸", @"主畫面壁紙", @"Home Screen Wallpaper");
}

static NSString *LCWStatusText(void) {
    if (!LCWEnabled()) return LCWLoc(@"已关闭", @"已關閉", @"Off");
    if (!LCWHasWallpaperFile()) return LCWLoc(@"未设置", @"未設定", @"Not Set");
    return LCWLoc(@"已开启", @"已開啟", @"On");
}

#pragma mark - Wallpaper View

static const char kLCWWallpaperKey;

@interface LCWallpaperView : UIView
@property(nonatomic, weak) UICollectionView *collectionView;
@property(nonatomic, strong) UIImageView *imageView;
@property(nonatomic, strong) UIImageView *blurImageView;
@property(nonatomic, strong) UIView *dimView;
@property(nonatomic, assign) NSInteger appliedRevision;
- (void)reload;
@end

@implementation LCWallpaperView

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.clipsToBounds = YES;
        self.backgroundColor = UIColor.clearColor;
        self.userInteractionEnabled = NO;
        self.accessibilityElementsHidden = YES;
        self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        self.appliedRevision = -1;

        _imageView = [[UIImageView alloc] initWithFrame:self.bounds];
        _imageView.contentMode = UIViewContentModeScaleAspectFill;
        _imageView.clipsToBounds = YES;
        _imageView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [self addSubview:_imageView];

        _blurImageView = [[UIImageView alloc] initWithFrame:self.bounds];
        _blurImageView.contentMode = UIViewContentModeScaleAspectFill;
        _blurImageView.clipsToBounds = YES;
        _blurImageView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _blurImageView.hidden = YES;
        [self addSubview:_blurImageView];

        _dimView = [[UIView alloc] initWithFrame:self.bounds];
        _dimView.backgroundColor = UIColor.blackColor;
        _dimView.userInteractionEnabled = NO;
        _dimView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [self addSubview:_dimView];

        [NSNotificationCenter.defaultCenter addObserver:self
                                               selector:@selector(reload)
                                                   name:LCWChangeNote
                                                 object:nil];
        [self reload];
    }
    return self;
}

- (void)reload {
    self.appliedRevision = gLCWRevision;
    UIImage *img = LCWWallpaperImage();
    if (self.imageView.image != img) self.imageView.image = img;

    CGFloat blur = LCWNumber(LCWPrefBlur, 0.0);
    LCWSetBlurredImage(self.blurImageView, img, blur);

    LCWApplyDim(self.dimView, LCWNumber(LCWPrefDarken, 0.0));

    self.hidden = (img == nil);
    if (self.collectionView) {
        self.collectionView.backgroundColor = self.hidden ? UIColor.systemBackgroundColor : UIColor.clearColor;
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];
    self.imageView.frame = self.bounds;
    self.blurImageView.frame = self.bounds;
    self.dimView.frame = self.bounds;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

@end

#pragma mark - Attach wallpaper to LCAppGrid's collection view

static BOOL LCWHasClassSuffix(id obj, const char *suffix, size_t slen) {
    if (!obj) return NO;
    const char *name = class_getName(object_getClass(obj));
    if (!name) return NO;
    size_t len = strlen(name);
    return len >= slen && strcmp(name + len - slen, suffix) == 0;
}

static BOOL LCWIsAppGridObject(id obj) {
    static const char suffix[] = "LCAppGrid";
    return LCWHasClassSuffix(obj, suffix, sizeof(suffix) - 1);
}

static CGFloat LCWPreviewAspectRatioForWindow(UIWindow *window) {
    UICollectionView *cv = gLCWAppGridCollection;
    // Only trust the app grid when it belongs to the preview's own window/scene.
    if (cv && (!window || cv.window == window)) {
        CGRect b = cv.bounds;
        if (b.size.width > 1.0 && b.size.height > 1.0) return b.size.width / b.size.height;
    }
    UIWindow *win = window ?: LCWForegroundKeyWindow();
    if (win) {
        CGRect b = win.bounds;
        if (b.size.width > 1.0 && b.size.height > 1.0) return b.size.width / b.size.height;
    }
    CGRect sb = UIScreen.mainScreen.bounds;
    return sb.size.height > 1.0 ? sb.size.width / sb.size.height : 0.5625;
}

static void LCWAttachWallpaperToCollection(UICollectionView *cv) {
    if (!cv) return;
    gLCWAppGridCollection = cv;
    LCWallpaperView *wv = objc_getAssociatedObject(cv, &kLCWWallpaperKey);
    if (![wv isKindOfClass:LCWallpaperView.class]) {
        wv = [[LCWallpaperView alloc] initWithFrame:cv.bounds];
        wv.collectionView = cv;
        objc_setAssociatedObject(cv, &kLCWWallpaperKey, wv, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        NSLog(@"[LCWallpaper] attached to app grid collection");
    }
    if (!CGRectEqualToRect(wv.frame, cv.bounds)) wv.frame = cv.bounds;
    if (wv.appliedRevision != gLCWRevision) [wv reload];
    if (cv.backgroundView != wv) cv.backgroundView = wv;
    cv.backgroundColor = wv.hidden ? UIColor.systemBackgroundColor : UIColor.clearColor;
    // Hide the home grid's vertical scroll indicator without touching other lists.
    if (cv.showsVerticalScrollIndicator) cv.showsVerticalScrollIndicator = NO;
}

// LCAppGridView.init sets collection.dropDelegate = self without implementing
// collectionView:dropPreviewParametersForItemAtIndexPath:. coordinator.drop(_:toItemAt:)
// then uses default drop preview parameters whose backgroundColor is nil, so UIKit
// draws an opaque near-black backdrop over the whole cell bounds during the drop
// animation. UICollectionView caches delegate capabilities at assignment time, so
// the method must exist BEFORE setDropDelegate: runs.
// Note the exact UIKit ObjC selectors end with "AtIndexPath:" (not "At:"); using
// the wrong selector is why the previous preview-hook attempt was never called.
static IMP gOrigCVSetDropDelegate = NULL;
static IMP gOrigDragPreviewParams = NULL;

static UIDragPreviewParameters *LCWDropPreviewParameters(id self, SEL _cmd, UICollectionView *cv, NSIndexPath *ip) {
    UIDragPreviewParameters *p = nil;
    if (gOrigDragPreviewParams) {
        p = ((UIDragPreviewParameters *(*)(id, SEL, UICollectionView *, NSIndexPath *))gOrigDragPreviewParams)(
            self, @selector(collectionView:dragPreviewParametersForItemAtIndexPath:), cv, ip);
    }
    if (!p) p = [[UIDragPreviewParameters alloc] init];
    p.backgroundColor = UIColor.clearColor;
    return p;
}

static void LCWCVSetDropDelegate(UICollectionView *self, SEL _cmd, id delegate) {
    if (LCWIsAppGridObject(delegate)) {
        Class cls = object_getClass(delegate);
        SEL dragSel = @selector(collectionView:dragPreviewParametersForItemAtIndexPath:);
        Method dragMethod = class_getInstanceMethod(cls, dragSel);
        if (dragMethod) gOrigDragPreviewParams = method_getImplementation(dragMethod);
        SEL dropSel = @selector(collectionView:dropPreviewParametersForItemAtIndexPath:);
        if (!class_getInstanceMethod(cls, dropSel)) {
            class_addMethod(cls, dropSel, (IMP)LCWDropPreviewParameters, "@@:@@");
        }
    }
    if (gOrigCVSetDropDelegate) {
        ((void (*)(id, SEL, id))gOrigCVSetDropDelegate)(self, _cmd, delegate);
    }
}

#pragma mark - Settings row injection into the host's SwiftUI Settings list

static const char kLCWInjectorKey;
static const char kLCWRegisteredKey;

// The Interface section owns the only UIStepper in Settings (icon columns), so its
// presence in a visible cell is a language-independent anchor for that section.
static BOOL LCWViewContainsStepper(UIView *view) {
    if ([view isKindOfClass:UIStepper.class]) return YES;
    for (UIView *sub in view.subviews) {
        if (LCWViewContainsStepper(sub)) return YES;
    }
    return NO;
}

static UIViewController *LCWNearestViewController(UIView *view) {
    UIResponder *responder = view;
    while (responder) {
        if ([responder isKindOfClass:UIViewController.class]) return (UIViewController *)responder;
        responder = responder.nextResponder;
    }
    return nil;
}

static Class LCWBaseClass(id obj) {
    if (!obj) return Nil;
    Class cls = object_getClass(obj);
    if (!cls) return Nil;
    const char *name = class_getName(cls);
    if (name && strncmp(name, "LCWSub_", 7) == 0) return class_getSuperclass(cls);
    return cls;
}

static IMP LCWBaseIMP(id obj, SEL sel) {
    Class base = LCWBaseClass(obj);
    if (!base || !class_respondsToSelector(base, sel)) return NULL;
    return class_getMethodImplementation(base, sel);
}

static void LCWOpenWallpaperSettings(UIViewController *host);

@interface LCWListInjector : NSObject
@property (nonatomic, weak) UICollectionView *collectionView;
@property (nonatomic, weak) UITableView *tableView;
@property (nonatomic, assign) NSInteger targetSection;
@property (nonatomic, assign) CFTimeInterval lastScan;
@property (nonatomic, assign) BOOL reloadScheduled;
@property (nonatomic, assign) BOOL reloadPending;
- (NSInteger)originalItemCountForCollectionView:(UICollectionView *)cv;
- (UICollectionViewCell *)wallpaperCellForCollectionView:(UICollectionView *)cv indexPath:(NSIndexPath *)ip;
- (UITableViewCell *)wallpaperCellForTableView:(UITableView *)tv indexPath:(NSIndexPath *)ip;
- (void)ensureSwizzled;
- (void)scheduleReload;
- (void)scanIfNeeded;
@end

static void LCWSwizzleListObject(id obj);

@implementation LCWListInjector

- (instancetype)init {
    if ((self = [super init])) {
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(configChanged)
                                                     name:LCWChangeNote
                                                   object:nil];
    }
    return self;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)configChanged {
    if (self.targetSection >= 0) [self scheduleReload];
}

- (NSInteger)originalItemCountForCollectionView:(UICollectionView *)cv {
    id ds = cv.dataSource;
    Class base = LCWBaseClass(ds);
    SEL sel = @selector(collectionView:numberOfItemsInSection:);
    if (!base || !class_respondsToSelector(base, sel)) return 0;
    IMP imp = class_getMethodImplementation(base, sel);
    if (!imp) return 0;
    return ((NSInteger (*)(id, SEL, UICollectionView *, NSInteger))imp)(ds, sel, cv, self.targetSection);
}

- (UICollectionViewCell *)wallpaperCellForCollectionView:(UICollectionView *)cv indexPath:(NSIndexPath *)ip {
    static NSString *const rid = @"LCWallpaperRowCell";
    if (!objc_getAssociatedObject(cv, &kLCWRegisteredKey)) {
        [cv registerClass:UICollectionViewListCell.class forCellWithReuseIdentifier:rid];
        objc_setAssociatedObject(cv, &kLCWRegisteredKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    UICollectionViewListCell *cell = (UICollectionViewListCell *)[cv dequeueReusableCellWithReuseIdentifier:rid forIndexPath:ip];
    UIListContentConfiguration *cfg = [UIListContentConfiguration valueCellConfiguration];
    cfg.text = LCWWallpaperTitle();
    cfg.secondaryText = LCWStatusText();
    cell.contentConfiguration = cfg;
    cell.accessories = @[ [UICellAccessoryDisclosureIndicator new] ];
    return cell;
}

- (UITableViewCell *)wallpaperCellForTableView:(UITableView *)tv indexPath:(NSIndexPath *)ip {
    (void)tv; (void)ip;
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    UIListContentConfiguration *cfg = [UIListContentConfiguration cellConfiguration];
    cfg.text = LCWWallpaperTitle();
    cfg.secondaryText = LCWStatusText();
    cell.contentConfiguration = cfg;
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}

- (void)ensureSwizzled {
    if (self.collectionView) {
        LCWSwizzleListObject(self.collectionView.dataSource);
        LCWSwizzleListObject(self.collectionView.delegate);
    } else if (self.tableView) {
        LCWSwizzleListObject(self.tableView.dataSource);
        LCWSwizzleListObject(self.tableView.delegate);
    }
}

- (void)scheduleReload {
    if (self.reloadScheduled) return;
    self.reloadScheduled = YES;
    __weak LCWListInjector *weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        LCWListInjector *strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf.reloadScheduled = NO;
        UICollectionView *cv = strongSelf.collectionView;
        if (cv) {
            if (cv.window) { strongSelf.reloadPending = NO; [cv reloadData]; }
            else strongSelf.reloadPending = YES;
            return;
        }
        UITableView *tv = strongSelf.tableView;
        if (tv) {
            if (tv.window) { strongSelf.reloadPending = NO; [tv reloadData]; }
            else strongSelf.reloadPending = YES;
        }
    });
}

- (void)openSettingsFromView:(UIView *)source {
    UIViewController *host = LCWNearestViewController(source);
    if (host) LCWOpenWallpaperSettings(host);
}

- (BOOL)isAppGridCollectionView:(UICollectionView *)cv {
    return LCWIsAppGridObject(cv.delegate) || LCWIsAppGridObject(cv.dataSource);
}

- (NSInteger)findInterfaceSectionInCollectionView:(UICollectionView *)cv {
    if ([self isAppGridCollectionView:cv]) return -1;
    for (UICollectionViewCell *cell in cv.visibleCells) {
        if (LCWViewContainsStepper(cell)) {
            NSIndexPath *ip = [cv indexPathForCell:cell];
            if (ip) return ip.section;
        }
    }
    return -1;
}

- (NSInteger)findInterfaceSectionInTableView:(UITableView *)tv {
    for (UITableViewCell *cell in tv.visibleCells) {
        if (LCWViewContainsStepper(cell)) {
            NSIndexPath *ip = [tv indexPathForCell:cell];
            if (ip) return ip.section;
        }
    }
    return -1;
}

- (void)scanIfNeeded {
    if (self.targetSection >= 0) return;
    CFTimeInterval now = CFAbsoluteTimeGetCurrent();
    if (now - self.lastScan < 0.15) return;
    self.lastScan = now;

    NSInteger found = -1;
    if (self.collectionView) found = [self findInterfaceSectionInCollectionView:self.collectionView];
    else if (self.tableView) found = [self findInterfaceSectionInTableView:self.tableView];

    if (found < 0) return;
    self.targetSection = found;
    NSLog(@"[LCWallpaper] injected settings row at section %ld", (long)found);
    [self ensureSwizzled];
    [self scheduleReload];
}

@end

#pragma mark - Dynamic data source / delegate overrides

static NSInteger LCWCVNumberOfItems(id self, SEL _cmd, UICollectionView *cv, NSInteger section);
static id LCWCVLogCellForItem(id self, SEL _cmd, UICollectionView *cv, NSIndexPath *ip);
static void LCWCVLogDidSelectItem(id self, SEL _cmd, UICollectionView *cv, NSIndexPath *ip);
static BOOL LCWCVShouldSelectItem(id self, SEL _cmd, UICollectionView *cv, NSIndexPath *ip);
static BOOL LCWCVShouldHighlightItem(id self, SEL _cmd, UICollectionView *cv, NSIndexPath *ip);
static CGSize LCWCVSizeForItem(id self, SEL _cmd, UICollectionView *cv, UICollectionViewLayout *layout, NSIndexPath *ip);
static NSInteger LCWTVNumberOfRows(id self, SEL _cmd, UITableView *tv, NSInteger section);
static id LCWTVLogCellForRow(id self, SEL _cmd, UITableView *tv, NSIndexPath *ip);
static void LCWTVLogDidSelectRow(id self, SEL _cmd, UITableView *tv, NSIndexPath *ip);
static CGFloat LCWTVHeightForRow(id self, SEL _cmd, UITableView *tv, NSIndexPath *ip);

static Class LCWDynamicSubclass(Class base) {
    if (!base) return Nil;
    NSString *name = [NSString stringWithFormat:@"LCWSub_%s", class_getName(base)];
    Class dyn = NSClassFromString(name);
    if (dyn) return dyn;
    dyn = objc_allocateClassPair(base, name.UTF8String, 0);
    if (!dyn) return Nil;

    SEL s;
    s = @selector(collectionView:numberOfItemsInSection:);
    class_addMethod(dyn, s, (IMP)LCWCVNumberOfItems, "q@:@q");
    s = @selector(collectionView:cellForItemAtIndexPath:);
    class_addMethod(dyn, s, (IMP)LCWCVLogCellForItem, "@@:@@");
    s = @selector(collectionView:didSelectItemAtIndexPath:);
    class_addMethod(dyn, s, (IMP)LCWCVLogDidSelectItem, "v@:@@");
    s = @selector(collectionView:shouldSelectItemAtIndexPath:);
    class_addMethod(dyn, s, (IMP)LCWCVShouldSelectItem, "B@:@@");
    s = @selector(collectionView:shouldHighlightItemAtIndexPath:);
    class_addMethod(dyn, s, (IMP)LCWCVShouldHighlightItem, "B@:@@");
    s = @selector(collectionView:layout:sizeForItemAtIndexPath:);
    if (class_respondsToSelector(base, s)) {
        class_addMethod(dyn, s, (IMP)LCWCVSizeForItem, "{CGSize=dd}@:@@@");
    }

    s = @selector(tableView:numberOfRowsInSection:);
    class_addMethod(dyn, s, (IMP)LCWTVNumberOfRows, "q@:@q");
    s = @selector(tableView:cellForRowAtIndexPath:);
    class_addMethod(dyn, s, (IMP)LCWTVLogCellForRow, "@@:@@");
    s = @selector(tableView:didSelectRowAtIndexPath:);
    class_addMethod(dyn, s, (IMP)LCWTVLogDidSelectRow, "v@:@@");
    s = @selector(tableView:heightForRowAtIndexPath:);
    if (class_respondsToSelector(base, s)) {
        class_addMethod(dyn, s, (IMP)LCWTVHeightForRow, "d@:@@");
    }
    objc_registerClassPair(dyn);
    return dyn;
}

static void LCWSwizzleListObject(id obj) {
    if (!obj) return;
    Class cls = object_getClass(obj);
    if (!cls) return;
    const char *name = class_getName(cls);
    if (!name || strncmp(name, "LCWSub_", 7) == 0) return;
    Class dyn = LCWDynamicSubclass(cls);
    if (!dyn) return;
    object_setClass(obj, dyn);
}

#pragma mark UICollectionView overrides

static NSInteger LCWCVNumberOfItems(id self, SEL _cmd, UICollectionView *cv, NSInteger section) {
    IMP imp = LCWBaseIMP(self, _cmd);
    NSInteger count = imp ? ((NSInteger (*)(id, SEL, UICollectionView *, NSInteger))imp)(self, _cmd, cv, section) : 0;
    LCWListInjector *inj = objc_getAssociatedObject(cv, &kLCWInjectorKey);
    if (inj && inj.targetSection == section) return count + 1;
    return count;
}

static id LCWCVLogCellForItem(id self, SEL _cmd, UICollectionView *cv, NSIndexPath *ip) {
    LCWListInjector *inj = objc_getAssociatedObject(cv, &kLCWInjectorKey);
    if (inj && ip.section == inj.targetSection && ip.item == [inj originalItemCountForCollectionView:cv]) {
        return [inj wallpaperCellForCollectionView:cv indexPath:ip];
    }
    IMP imp = LCWBaseIMP(self, _cmd);
    if (!imp) return [[UICollectionViewCell alloc] initWithFrame:CGRectZero];
    return ((id (*)(id, SEL, UICollectionView *, NSIndexPath *))imp)(self, _cmd, cv, ip);
}

static void LCWCVLogDidSelectItem(id self, SEL _cmd, UICollectionView *cv, NSIndexPath *ip) {
    LCWListInjector *inj = objc_getAssociatedObject(cv, &kLCWInjectorKey);
    if (inj && ip.section == inj.targetSection && ip.item == [inj originalItemCountForCollectionView:cv]) {
        [cv deselectItemAtIndexPath:ip animated:NO];
        [inj openSettingsFromView:cv];
        return;
    }
    IMP imp = LCWBaseIMP(self, _cmd);
    if (imp) ((void (*)(id, SEL, UICollectionView *, NSIndexPath *))imp)(self, _cmd, cv, ip);
}

static BOOL LCWCVShouldSelectItem(id self, SEL _cmd, UICollectionView *cv, NSIndexPath *ip) {
    LCWListInjector *inj = objc_getAssociatedObject(cv, &kLCWInjectorKey);
    if (inj && ip.section == inj.targetSection && ip.item == [inj originalItemCountForCollectionView:cv]) return YES;
    IMP imp = LCWBaseIMP(self, _cmd);
    if (!imp) return YES;
    return ((BOOL (*)(id, SEL, UICollectionView *, NSIndexPath *))imp)(self, _cmd, cv, ip);
}

static BOOL LCWCVShouldHighlightItem(id self, SEL _cmd, UICollectionView *cv, NSIndexPath *ip) {
    LCWListInjector *inj = objc_getAssociatedObject(cv, &kLCWInjectorKey);
    if (inj && ip.section == inj.targetSection && ip.item == [inj originalItemCountForCollectionView:cv]) return YES;
    IMP imp = LCWBaseIMP(self, _cmd);
    if (!imp) return YES;
    return ((BOOL (*)(id, SEL, UICollectionView *, NSIndexPath *))imp)(self, _cmd, cv, ip);
}

static CGSize LCWCVSizeForItem(id self, SEL _cmd, UICollectionView *cv, UICollectionViewLayout *layout, NSIndexPath *ip) {
    (void)layout;
    LCWListInjector *inj = objc_getAssociatedObject(cv, &kLCWInjectorKey);
    if (inj && ip.section == inj.targetSection && ip.item == [inj originalItemCountForCollectionView:cv]) {
        return CGSizeMake(CGRectGetWidth(cv.bounds), 47.0);
    }
    IMP imp = LCWBaseIMP(self, _cmd);
    if (!imp) return CGSizeMake(44.0, 44.0);
    return ((CGSize (*)(id, SEL, UICollectionView *, UICollectionViewLayout *, NSIndexPath *))imp)(self, _cmd, cv, layout, ip);
}

#pragma mark UITableView overrides

static NSInteger LCWTVOriginalRowCount(LCWListInjector *inj, UITableView *tv) {
    id ds = tv.dataSource;
    Class base = LCWBaseClass(ds);
    SEL sel = @selector(tableView:numberOfRowsInSection:);
    if (!base || !class_respondsToSelector(base, sel)) return 0;
    IMP imp = class_getMethodImplementation(base, sel);
    if (!imp) return 0;
    return ((NSInteger (*)(id, SEL, UITableView *, NSInteger))imp)(ds, sel, tv, inj.targetSection);
}

static NSInteger LCWTVNumberOfRows(id self, SEL _cmd, UITableView *tv, NSInteger section) {
    IMP imp = LCWBaseIMP(self, _cmd);
    NSInteger count = imp ? ((NSInteger (*)(id, SEL, UITableView *, NSInteger))imp)(self, _cmd, tv, section) : 0;
    LCWListInjector *inj = objc_getAssociatedObject(tv, &kLCWInjectorKey);
    if (inj && inj.targetSection == section) return count + 1;
    return count;
}

static id LCWTVLogCellForRow(id self, SEL _cmd, UITableView *tv, NSIndexPath *ip) {
    LCWListInjector *inj = objc_getAssociatedObject(tv, &kLCWInjectorKey);
    if (inj && ip.section == inj.targetSection && ip.row == LCWTVOriginalRowCount(inj, tv)) {
        return [inj wallpaperCellForTableView:tv indexPath:ip];
    }
    IMP imp = LCWBaseIMP(self, _cmd);
    if (!imp) return [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    return ((id (*)(id, SEL, UITableView *, NSIndexPath *))imp)(self, _cmd, tv, ip);
}

static void LCWTVLogDidSelectRow(id self, SEL _cmd, UITableView *tv, NSIndexPath *ip) {
    LCWListInjector *inj = objc_getAssociatedObject(tv, &kLCWInjectorKey);
    if (inj && ip.section == inj.targetSection && ip.row == LCWTVOriginalRowCount(inj, tv)) {
        [tv deselectRowAtIndexPath:ip animated:YES];
        [inj openSettingsFromView:tv];
        return;
    }
    IMP imp = LCWBaseIMP(self, _cmd);
    if (imp) ((void (*)(id, SEL, UITableView *, NSIndexPath *))imp)(self, _cmd, tv, ip);
}

static CGFloat LCWTVHeightForRow(id self, SEL _cmd, UITableView *tv, NSIndexPath *ip) {
    LCWListInjector *inj = objc_getAssociatedObject(tv, &kLCWInjectorKey);
    if (inj && ip.section == inj.targetSection && ip.row == LCWTVOriginalRowCount(inj, tv)) return 47.0;
    IMP imp = LCWBaseIMP(self, _cmd);
    if (!imp) return 44.0;
    return ((CGFloat (*)(id, SEL, UITableView *, NSIndexPath *))imp)(self, _cmd, tv, ip);
}

#pragma mark - Layout hooks that drive detection and attachment

static IMP gOrigCVLayout = NULL;
static IMP gOrigTVLayout = NULL;
static IMP gOrigCVSetDataSource = NULL;

static void LCWCVSetDataSource(id self, SEL _cmd, id dataSource) {
    if (gOrigCVSetDataSource) ((void (*)(id, SEL, id))gOrigCVSetDataSource)(self, _cmd, dataSource);
    if (LCWIsAppGridObject(dataSource)) {
        LCWAttachWallpaperToCollection((UICollectionView *)self);
    }
}

static BOOL LCWIsOwnSettingsTableView(UITableView *tv) {
    UIViewController *vc = LCWNearestViewController(tv);
    if (!vc) return NO;
    const char *name = class_getName(object_getClass(vc));
    return name && strcmp(name, "LCWallpaperSettingsController") == 0;
}

static void LCWCVLayoutSubviews(UICollectionView *self, SEL _cmd) {
    if (gOrigCVLayout) ((void (*)(id, SEL))gOrigCVLayout)(self, _cmd);
    if (!self.window) return;
    if (LCWIsAppGridObject(self.dataSource) || LCWIsAppGridObject(self.delegate)) {
        LCWAttachWallpaperToCollection(self);
        return;
    }
    LCWListInjector *inj = objc_getAssociatedObject(self, &kLCWInjectorKey);
    if (!inj) {
        inj = [LCWListInjector new];
        inj.collectionView = self;
        inj.targetSection = -1;
        objc_setAssociatedObject(self, &kLCWInjectorKey, inj, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    [inj scanIfNeeded];
    // The settings list is off-screen while our own page is pushed on top. A
    // config change then marks reloadPending and is flushed once the list returns
    // to a window, so the row's status text never stays stale.
    if (inj.targetSection >= 0 && inj.reloadPending) [inj scheduleReload];
}

static void LCWTVLayoutSubviews(UITableView *self, SEL _cmd) {
    if (gOrigTVLayout) ((void (*)(id, SEL))gOrigTVLayout)(self, _cmd);
    if (!self.window || LCWIsOwnSettingsTableView(self)) return;
    LCWListInjector *inj = objc_getAssociatedObject(self, &kLCWInjectorKey);
    if (!inj) {
        inj = [LCWListInjector new];
        inj.tableView = self;
        inj.targetSection = -1;
        objc_setAssociatedObject(self, &kLCWInjectorKey, inj, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    [inj scanIfNeeded];
    if (inj.targetSection >= 0 && inj.reloadPending) [inj scheduleReload];
}

#pragma mark - Wallpaper settings page

static const CGFloat kLCWPreviewRing = 4.0;

@interface LCWPreviewCell : UITableViewCell
@property(nonatomic, strong) UIView *previewFrame;
@property(nonatomic, strong) UIImageView *wallpaperView;
@property(nonatomic, strong) UIImageView *blurImageView;
@property(nonatomic, strong) UIView *dimOverlay;
@property(nonatomic, strong) NSLayoutConstraint *frameWidth;
@property(nonatomic, strong) NSLayoutConstraint *frameHeight;
@property(nonatomic, strong) NSLayoutConstraint *previewWidth;
@property(nonatomic, strong) NSLayoutConstraint *previewHeight;
- (void)updateAspectRatio;
@end

@implementation LCWPreviewCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    if ((self = [super initWithStyle:style reuseIdentifier:reuseIdentifier])) {
        self.selectionStyle = UITableViewCellSelectionStyleNone;
        // No inset-grouped card behind the preview: only the tight frame around
        // the wallpaper is visible, so it never looks like a block inside a block.
        self.backgroundColor = UIColor.clearColor;
        self.contentView.backgroundColor = UIColor.clearColor;

        _previewFrame = [[UIView alloc] initWithFrame:CGRectZero];
        _previewFrame.translatesAutoresizingMaskIntoConstraints = NO;
        _previewFrame.backgroundColor = UIColor.secondarySystemFillColor;
        _previewFrame.layer.cornerRadius = 16.0;
        _previewFrame.layer.borderWidth = 1.0;
        _previewFrame.layer.borderColor = UIColor.separatorColor.CGColor;
        _previewFrame.clipsToBounds = YES;
        [self.contentView addSubview:_previewFrame];

        _wallpaperView = [[UIImageView alloc] initWithFrame:CGRectZero];
        _wallpaperView.translatesAutoresizingMaskIntoConstraints = NO;
        _wallpaperView.contentMode = UIViewContentModeScaleAspectFill;
        _wallpaperView.clipsToBounds = YES;
        _wallpaperView.layer.cornerRadius = 12.0;
        _wallpaperView.backgroundColor = UIColor.clearColor;
        [_previewFrame addSubview:_wallpaperView];

        _blurImageView = [[UIImageView alloc] initWithFrame:CGRectZero];
        _blurImageView.translatesAutoresizingMaskIntoConstraints = NO;
        _blurImageView.contentMode = UIViewContentModeScaleAspectFill;
        _blurImageView.clipsToBounds = YES;
        _blurImageView.hidden = YES;
        [_wallpaperView addSubview:_blurImageView];

        _dimOverlay = [[UIView alloc] initWithFrame:CGRectZero];
        _dimOverlay.translatesAutoresizingMaskIntoConstraints = NO;
        _dimOverlay.backgroundColor = UIColor.blackColor;
        _dimOverlay.userInteractionEnabled = NO;
        [_wallpaperView addSubview:_dimOverlay];

        _frameWidth = [_previewFrame.widthAnchor constraintEqualToConstant:180.0];
        _frameHeight = [_previewFrame.heightAnchor constraintEqualToConstant:180.0];
        _previewWidth = [_wallpaperView.widthAnchor constraintEqualToConstant:172.0];
        _previewHeight = [_wallpaperView.heightAnchor constraintEqualToConstant:172.0];
        [NSLayoutConstraint activateConstraints:@[
            [_previewFrame.centerXAnchor constraintEqualToAnchor:self.contentView.centerXAnchor],
            [_previewFrame.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:8.0],
            [_previewFrame.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-8.0],
            _frameWidth,
            _frameHeight,
            [_wallpaperView.centerXAnchor constraintEqualToAnchor:_previewFrame.centerXAnchor],
            [_wallpaperView.centerYAnchor constraintEqualToAnchor:_previewFrame.centerYAnchor],
            _previewWidth,
            _previewHeight,
            [_blurImageView.leadingAnchor constraintEqualToAnchor:_wallpaperView.leadingAnchor],
            [_blurImageView.trailingAnchor constraintEqualToAnchor:_wallpaperView.trailingAnchor],
            [_blurImageView.topAnchor constraintEqualToAnchor:_wallpaperView.topAnchor],
            [_blurImageView.bottomAnchor constraintEqualToAnchor:_wallpaperView.bottomAnchor],
            [_dimOverlay.leadingAnchor constraintEqualToAnchor:_wallpaperView.leadingAnchor],
            [_dimOverlay.trailingAnchor constraintEqualToAnchor:_wallpaperView.trailingAnchor],
            [_dimOverlay.topAnchor constraintEqualToAnchor:_wallpaperView.topAnchor],
            [_dimOverlay.bottomAnchor constraintEqualToAnchor:_wallpaperView.bottomAnchor],
        ]];
        [self updateAspectRatio];
    }
    return self;
}

// The wallpaper keeps the exact aspect ratio of the real LCAppGrid surface;
// _previewFrame is just one thin ring (kLCWPreviewRing) larger on every side.
// Rotation and Split View resize call this from layoutSubviews; the epsilon
// guard avoids redundant constraint updates.
- (void)updateAspectRatio {
    CGFloat availWidth = CGRectGetWidth(self.contentView.bounds) - 32.0;
    if (availWidth < 80.0) availWidth = CGRectGetWidth(UIScreen.mainScreen.bounds) - 32.0;
    if (availWidth < 80.0) availWidth = 280.0;
    CGFloat ratio = LCWPreviewAspectRatioForWindow(self.window);
    if (!(ratio > 0.1 && ratio < 10.0)) ratio = 0.5625;
    CGFloat w = availWidth - 2.0 * kLCWPreviewRing;
    CGFloat h = w / ratio;
    if (h > 240.0 - 2.0 * kLCWPreviewRing) {
        h = 240.0 - 2.0 * kLCWPreviewRing;
        w = h * ratio;
    }
    CGFloat fw = w + 2.0 * kLCWPreviewRing;
    CGFloat fh = h + 2.0 * kLCWPreviewRing;
    if (fabs(_previewWidth.constant - w) > 0.5) _previewWidth.constant = w;
    if (fabs(_previewHeight.constant - h) > 0.5) _previewHeight.constant = h;
    if (fabs(_frameWidth.constant - fw) > 0.5) _frameWidth.constant = fw;
    if (fabs(_frameHeight.constant - fh) > 0.5) _frameHeight.constant = fh;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    [self updateAspectRatio];
}

- (void)applyBlur:(CGFloat)blur darken:(CGFloat)darken {
    LCWSetBlurredImage(self.blurImageView, self.wallpaperView.image, blur);
    LCWApplyDim(self.dimOverlay, darken);
}

@end

@interface LCWSliderCell : UITableViewCell
@property(nonatomic, strong) UILabel *titleLabel;
@property(nonatomic, strong) UISlider *slider;
@property(nonatomic, strong) UILabel *valueLabel;
@end

@implementation LCWSliderCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    if ((self = [super initWithStyle:style reuseIdentifier:reuseIdentifier])) {
        self.selectionStyle = UITableViewCellSelectionStyleNone;
        _titleLabel = [UILabel new];
        _titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
        _slider = [UISlider new];
        _slider.continuous = YES;
        _valueLabel = [UILabel new];
        _valueLabel.font = [UIFont monospacedDigitSystemFontOfSize:14.0 weight:UIFontWeightRegular];
        _valueLabel.textColor = UIColor.secondaryLabelColor;
        _valueLabel.textAlignment = NSTextAlignmentRight;

        UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[_titleLabel, _slider, _valueLabel]];
        stack.axis = UILayoutConstraintAxisHorizontal;
        stack.alignment = UIStackViewAlignmentCenter;
        stack.spacing = 12.0;
        stack.translatesAutoresizingMaskIntoConstraints = NO;
        [self.contentView addSubview:stack];
        [_titleLabel.widthAnchor constraintEqualToConstant:44.0].active = YES;
        [_valueLabel.widthAnchor constraintEqualToConstant:44.0].active = YES;
        [NSLayoutConstraint activateConstraints:@[
            [stack.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:16.0],
            [stack.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-16.0],
            [stack.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:10.0],
            [stack.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-10.0],
        ]];
    }
    return self;
}

@end

@interface LCWallpaperSettingsController : UITableViewController <PHPickerViewControllerDelegate>
@property(nonatomic, strong) LCWPreviewCell *previewCell;
@property(nonatomic, strong) LCWSliderCell *blurCell;
@property(nonatomic, strong) LCWSliderCell *darkenCell;
@property(nonatomic, strong) UISwitch *enableSwitch;
@end

@implementation LCWallpaperSettingsController

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = LCWWallpaperTitle();
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 60.0;

    self.previewCell = [[LCWPreviewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];

    self.blurCell = [[LCWSliderCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    self.blurCell.titleLabel.text = LCWLoc(@"模糊", @"模糊", @"Blur");
    self.blurCell.slider.value = (float)LCWNumber(LCWPrefBlur, 0.0);
    [self.blurCell.slider addTarget:self action:@selector(blurChanged:) forControlEvents:UIControlEventValueChanged];
    self.blurCell.valueLabel.text = [NSString stringWithFormat:@"%d%%", (int)lroundf(self.blurCell.slider.value * 100.0f)];

    self.darkenCell = [[LCWSliderCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    self.darkenCell.titleLabel.text = LCWLoc(@"变暗", @"變暗", @"Darken");
    self.darkenCell.slider.value = (float)LCWNumber(LCWPrefDarken, 0.0);
    [self.darkenCell.slider addTarget:self action:@selector(darkenChanged:) forControlEvents:UIControlEventValueChanged];
    self.darkenCell.valueLabel.text = [NSString stringWithFormat:@"%d%%", (int)lroundf(self.darkenCell.slider.value * 100.0f)];

    [self refreshPreview];
    // Cold-start: build the CI context, base, mip pyramid and current blur
    // strength now, so the first slider move is a warm cache lookup.
    LCWBlurEnsureWarm(LCWWallpaperImage(), (CGFloat)LCWNumber(LCWPrefBlur, 0.0));
}

- (void)refreshPreview {
    [self.previewCell updateAspectRatio];
    self.previewCell.wallpaperView.image = LCWWallpaperImage();
    [self.previewCell applyBlur:LCWNumber(LCWPrefBlur, 0.0) darken:LCWNumber(LCWPrefDarken, 0.0)];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    (void)tableView;
    return 3;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    (void)tableView;
    if (section == 0) return 1;
    if (section == 1) return LCWHasWallpaperFile() ? 3 : 2;
    return 2;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    (void)tableView;
    if (section == 2) return LCWLoc(@"效果", @"效果", @"Adjustments");
    return nil;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    (void)tableView;
    if (section == 1) return LCWLoc(@"壁纸固定在主屏幕图标下方，不随网格滚动。",
                                    @"壁紙固定在主畫面圖示下方，不隨網格滾動。",
                                    @"The wallpaper stays fixed behind the app grid.");
    if (section == 2) return LCWLoc(@"模糊和变暗可提升图标与文字在壁纸上的可读性。",
                                    @"模糊和變暗可提升圖示與文字在壁紙上的可讀性。",
                                    @"Blur and darkening improve icon and label legibility.");
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    (void)tableView;
    if (indexPath.section == 0) return self.previewCell;
    if (indexPath.section == 2) return indexPath.row == 0 ? self.blurCell : self.darkenCell;

    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    UIListContentConfiguration *cfg = [UIListContentConfiguration cellConfiguration];
    if (indexPath.row == 0) {
        cfg.text = LCWLoc(@"启用主屏幕壁纸", @"啟用主畫面壁紙", @"Home Screen Wallpaper");
        cell.contentConfiguration = cfg;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        UISwitch *toggle = [UISwitch new];
        toggle.on = LCWEnabled();
        [toggle addTarget:self action:@selector(toggleChanged:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = toggle;
        self.enableSwitch = toggle;
    } else if (indexPath.row == 1) {
        cfg = [UIListContentConfiguration valueCellConfiguration];
        cfg.text = LCWHasWallpaperFile()
            ? LCWLoc(@"更换壁纸…", @"更換壁紙…", @"Change Wallpaper…")
            : LCWLoc(@"选择壁纸…", @"選擇壁紙…", @"Choose Wallpaper…");
        cell.contentConfiguration = cfg;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    } else {
        cfg.text = LCWLoc(@"移除壁纸", @"移除壁紙", @"Remove Wallpaper");
        cfg.textProperties.color = UIColor.systemRedColor;
        cfg.textProperties.alignment = UIListContentTextAlignmentCenter;
        cell.contentConfiguration = cfg;
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section != 1) return;
    if (indexPath.row == 1) [self presentPicker];
    else if (indexPath.row == 2) [self removeWallpaper];
}

- (void)lcwDone:(id)sender {
    (void)sender;
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)toggleChanged:(UISwitch *)toggle {
    [LCWDefaults() setBool:toggle.on forKey:LCWPrefEnabled];
    [LCWDefaults() synchronize];
    [self refreshPreview];
    LCWNotifyChanged();
}

- (void)blurChanged:(UISlider *)slider {
    // Snap to the same 1% buckets the blur cache is keyed on, so sub-percent
    // finger jitter cannot request a re-render of the frame already shown.
    float snapped = lroundf(slider.value * 100.0f) / 100.0f;
    if (slider.value != snapped) slider.value = snapped;
    [LCWDefaults() setDouble:slider.value forKey:LCWPrefBlur];
    self.blurCell.valueLabel.text = [NSString stringWithFormat:@"%d%%", (int)lroundf(slider.value * 100.0f)];
    [self refreshPreview];
    LCWNotifyChanged();
}

- (void)darkenChanged:(UISlider *)slider {
    [LCWDefaults() setDouble:slider.value forKey:LCWPrefDarken];
    self.darkenCell.valueLabel.text = [NSString stringWithFormat:@"%d%%", (int)lroundf(slider.value * 100.0f)];
    [self refreshPreview];
    LCWNotifyChanged();
}

// Main thread only. Roll back a failed selection without invalidating an earlier
// valid one, then re-sync from disk: a preceding write may have succeeded while
// this token was active but its UI callback was skipped as expired.
- (void)lcwRollbackImportToken:(NSUInteger)token {
    if (token != gLCWImportToken) return;
    gLCWImportToken = token - 1;
    BOOL has = LCWHasWallpaperFile();
    LCWWallpaperImageInvalidate();
    [LCWDefaults() setBool:has forKey:LCWPrefEnabled];
    [LCWDefaults() synchronize];
    self.enableSwitch.on = has;
    [self refreshPreview];
    [self.tableView reloadData];
    LCWNotifyChanged();
}

- (void)presentPicker {
    PHPickerConfiguration *cfg = [[PHPickerConfiguration alloc] init];
    cfg.filter = [PHPickerFilter imagesFilter];
    cfg.selectionLimit = 1;
    PHPickerViewController *picker = [[PHPickerViewController alloc] initWithConfiguration:cfg];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results {
    [picker dismissViewControllerAnimated:YES completion:nil];
    NSItemProvider *provider = results.firstObject.itemProvider;
    if (!provider || ![provider canLoadObjectOfClass:UIImage.class]) return;
    NSUInteger token = ++gLCWImportToken;
    __weak LCWallpaperSettingsController *weakSelf = self;
    NSString *path = LCWWallpaperFile();
    [provider loadObjectOfClass:UIImage.class completionHandler:^(id<NSItemProviderReading> object, NSError *error) {
        UIImage *img = [object isKindOfClass:UIImage.class] ? (UIImage *)object : nil;
        if (!img) {
            NSLog(@"[LCWallpaper] import failed: image load error=%@", error.localizedDescription ?: @"unknown");
            dispatch_async(dispatch_get_main_queue(), ^{
                [weakSelf lcwRollbackImportToken:token];
            });
            return;
        }
        // Check the selection order on the main thread, then encode and write on
        // a serial queue so an older task can never overwrite a newer selection.
        dispatch_async(dispatch_get_main_queue(), ^{
            if (token != gLCWImportToken) return;
            dispatch_async(LCWImportQueue(), ^{
                NSData *data = UIImageJPEGRepresentation(img, 0.92);
                NSError *writeErr = nil;
                if (!data || ![[NSFileManager defaultManager] createDirectoryAtPath:LCWWallpaperDirectory()
                                                      withIntermediateDirectories:YES attributes:nil error:&writeErr] ||
                    ![data writeToFile:path options:NSDataWritingAtomic error:&writeErr]) {
                    NSLog(@"[LCWallpaper] import failed: %@", writeErr.localizedDescription ?: @"JPEG encode failed");
                    dispatch_async(dispatch_get_main_queue(), ^{
                        [weakSelf lcwRollbackImportToken:token];
                    });
                    return;
                }
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (token != gLCWImportToken) return;
                    LCWallpaperSettingsController *strongSelf = weakSelf;
                    LCWWallpaperImageInvalidate();
                    [LCWDefaults() setBool:YES forKey:LCWPrefEnabled];
                    [LCWDefaults() synchronize];
                    strongSelf.enableSwitch.on = YES;
                    [strongSelf refreshPreview];
                    [strongSelf.tableView reloadData];
                    LCWNotifyChanged();
                    // Prepare the base, mip pyramid and current strength while
                    // the user is still dismissing the picker.
                    LCWBlurEnsureWarm(LCWWallpaperImage(), (CGFloat)LCWNumber(LCWPrefBlur, 0.0));
                });
            });
        });
    }];
}

- (void)removeWallpaper {
    NSError *err = nil;
    if (![[NSFileManager defaultManager] removeItemAtPath:LCWWallpaperFile() error:&err]) {
        NSLog(@"[LCWallpaper] remove failed: %@", err.localizedDescription);
    }
    LCWWallpaperImageInvalidate();
    [LCWDefaults() setBool:NO forKey:LCWPrefEnabled];
    [LCWDefaults() synchronize];
    self.enableSwitch.on = NO;
    [self refreshPreview];
    [self.tableView reloadData];
    LCWNotifyChanged();
}

@end

static void LCWOpenWallpaperSettings(UIViewController *host) {
    if (!host) return;
    LCWallpaperSettingsController *vc = [LCWallpaperSettingsController new];
    UINavigationController *nav = host.navigationController;
    if (nav) {
        [nav pushViewController:vc animated:YES];
        return;
    }
    UINavigationController *wrap = [[UINavigationController alloc] initWithRootViewController:vc];
    vc.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                                                         target:vc
                                                                                         action:@selector(lcwDone:)];
    [host presentViewController:wrap animated:YES completion:nil];
}

#pragma mark - Hide the App counter at its localization source

// LCAppListView builds the footer with "lc.appList.appCounter %lld".localizeWithFormat(count).
// Shared.swift:211-227 shows .loc calls NSLocalizedString / Bundle.localizedString(forKey:...),
// both of which go through -[NSBundle localizedStringForKey:value:table:]. Returning @"" for
// this single key hides the counter in every language, leaves hideAppTip / installTip /
// manageInPrimaryTip intact, and never parses rendered text or touches private SwiftUI views.
static IMP gOrigBundleLocalizedString = NULL;
static IMP gOrigMainBundleLocalizedString = NULL;
static Class gMainBundleClass = Nil;

static NSString *LCWBundleLocalizedString(id self, SEL _cmd, NSString *key, NSString *value, NSString *table) {
    IMP orig = (gMainBundleClass && object_getClass(self) == gMainBundleClass && gOrigMainBundleLocalizedString)
               ? gOrigMainBundleLocalizedString : gOrigBundleLocalizedString;
    if ([key isEqualToString:@"lc.appList.appCounter %lld"]) return @"";
    if (!orig) return value ?: key;
    return ((NSString *(*)(id, SEL, NSString *, NSString *, NSString *))orig)(
        self, _cmd, key, value, table);
}

#pragma mark - Install

__attribute__((constructor))
static void LCWallpaperAddOnInstall(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // dispatch_once is per-image; a second copy of this dylib loaded from another
        // path would otherwise chain our own IMPs as the "original" implementations.
        if (objc_getClass("LCWallpaperAddOnInstalledMarker")) return;
        Class marker = objc_allocateClassPair(NSObject.class, "LCWallpaperAddOnInstalledMarker", 0);
        if (marker) objc_registerClassPair(marker);
        NSLog(@"[LCWallpaper] installing");
        SEL locSel = @selector(localizedStringForKey:value:table:);
        Method loc = class_getInstanceMethod(NSBundle.class, locSel);
        if (loc) {
            gOrigBundleLocalizedString = method_getImplementation(loc);
            method_setImplementation(loc, (IMP)LCWBundleLocalizedString);
        }
        // Handle the case where mainBundle is a private NSBundle subclass overriding the method.
        Class mbCls = object_getClass(NSBundle.mainBundle);
        if (mbCls && mbCls != NSBundle.class) {
            Method mbLoc = class_getInstanceMethod(mbCls, locSel);
            IMP mbImp = mbLoc ? method_getImplementation(mbLoc) : NULL;
            if (mbImp && mbImp != gOrigBundleLocalizedString && mbImp != (IMP)LCWBundleLocalizedString) {
                gOrigMainBundleLocalizedString = mbImp;
                gMainBundleClass = mbCls;
                method_setImplementation(mbLoc, (IMP)LCWBundleLocalizedString);
            }
        }
        Method setDS = class_getInstanceMethod(UICollectionView.class, @selector(setDataSource:));
        if (setDS) {
            gOrigCVSetDataSource = method_getImplementation(setDS);
            method_setImplementation(setDS, (IMP)LCWCVSetDataSource);
        }
        Method setDD = class_getInstanceMethod(UICollectionView.class, @selector(setDropDelegate:));
        if (setDD) {
            gOrigCVSetDropDelegate = method_getImplementation(setDD);
            method_setImplementation(setDD, (IMP)LCWCVSetDropDelegate);
        }
        Method cvLayout = class_getInstanceMethod(UICollectionView.class, @selector(layoutSubviews));
        if (cvLayout) {
            gOrigCVLayout = method_getImplementation(cvLayout);
            method_setImplementation(cvLayout, (IMP)LCWCVLayoutSubviews);
        }
        Method tvLayout = class_getInstanceMethod(UITableView.class, @selector(layoutSubviews));
        if (tvLayout) {
            gOrigTVLayout = method_getImplementation(tvLayout);
            method_setImplementation(tvLayout, (IMP)LCWTVLayoutSubviews);
        }
        // If a wallpaper is already on disk, populate the shared blur cache now.
        LCWBlurStartupWarm();
    });
}
