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

// The wallpaper is a static image behind the app grid, so blur is rendered
// directly into a derived UIImage with Core Image (native, public API). Both
// the home screen and the settings preview display the exact same blurred
// image, avoiding UIVisualEffectView's host-dependent effect settling on
// UICollectionView.backgroundView (where a paused animator can be committed to
// full blur regardless of fractionComplete).
static const CGFloat kLCWBlurDownscale = 0.35;
static const CGFloat kLCWBlurMaxRadius = 26.0; // points on the full-size image
static const NSUInteger kLCWBlurCacheLimit = 16;

static dispatch_queue_t LCWBlurQueue(void) {
    static dispatch_queue_t q = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ q = dispatch_queue_create("LCWallpaper.blur", DISPATCH_QUEUE_SERIAL); });
    return q;
}

static CIContext *LCWBlurCIContext(void) {
    static CIContext *ctx = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ ctx = [CIContext contextWithOptions:nil]; });
    return ctx;
}

static NSMutableDictionary<NSString *, UIImage *> *gLCWBlurCache = nil;
static NSMutableArray<NSString *> *gLCWBlurCacheOrder = nil;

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
    });
}

static void LCWBlurCacheClear(void) {
    @synchronized(LCWBlurLock()) {
        LCWBlurCacheInit();
        [gLCWBlurCache removeAllObjects];
        [gLCWBlurCacheOrder removeAllObjects];
    }
}

static UIImage *LCWBlurCacheGet(NSString *key) {
    @synchronized(LCWBlurLock()) {
        LCWBlurCacheInit();
        return gLCWBlurCache[key];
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

static UIImage *LCWRenderBlurredImage(UIImage *source, CGFloat blur) {
    if (!source || blur <= 0.001) return nil;
    NSString *key = LCWBlurKey(source, blur);
    UIImage *hit = LCWBlurCacheGet(key);
    if (hit) return hit;

    // Downscale through UIKit first so UIImage.imageOrientation (EXIF) is
    // respected; blurring hides the resolution loss and keeps dragging fast.
    CGSize small = CGSizeMake(MAX(1.0, floor(source.size.width * kLCWBlurDownscale)),
                              MAX(1.0, floor(source.size.height * kLCWBlurDownscale)));
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.opaque = YES;
    UIImage *smallImage = [[[UIGraphicsImageRenderer alloc] initWithSize:small format:fmt]
                           imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [source drawInRect:CGRectMake(0, 0, small.width, small.height)];
    }];
    CIImage *input = [[CIImage alloc] initWithCGImage:smallImage.CGImage];
    CGFloat radius = MAX(0.0, MIN(1.0, blur)) * kLCWBlurMaxRadius * kLCWBlurDownscale;
    CIImage *blurred = [[input imageByClampingToExtent]
                        imageByApplyingFilter:@"CIGaussianBlur"
                        withInputParameters:@{ kCIInputRadiusKey: @(radius) }];
    CGRect extent = input.extent;
    CGImageRef cg = [LCWBlurCIContext() createCGImage:blurred fromRect:extent];
    if (!cg) return nil;
    UIImage *out = [UIImage imageWithCGImage:cg scale:source.scale orientation:UIImageOrientationUp];
    CGImageRelease(cg);
    LCWBlurCachePut(key, out);
    return out;
}

static const char kLCWBlurTokenKey;
static volatile NSUInteger gLCWBlurRequestSeq = 0;

// Main thread only. Instant on cache hit; otherwise render on a serial queue
// and discard stale completions so the latest slider value always wins.
static void LCWSetBlurredImage(UIImageView *view, UIImage *source, CGFloat blur) {
    CGFloat v = MAX(0.0, MIN(1.0, blur));
    if (!source || v <= 0.001) {
        objc_setAssociatedObject(view, &kLCWBlurTokenKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        view.image = nil;
        view.hidden = YES;
        return;
    }
    view.hidden = NO;
    NSString *key = LCWBlurKey(source, v);
    UIImage *cached = LCWBlurCacheGet(key);
    if (cached) {
        objc_setAssociatedObject(view, &kLCWBlurTokenKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (view.image != cached) view.image = cached;
        return;
    }
    NSUInteger token = [objc_getAssociatedObject(view, &kLCWBlurTokenKey) unsignedIntegerValue] + 1;
    objc_setAssociatedObject(view, &kLCWBlurTokenKey, @(token), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    NSUInteger seq = ++gLCWBlurRequestSeq;
    __weak UIImageView *weakView = view;
    dispatch_async(LCWBlurQueue(), ^{
        // Skip obsolete slider positions instead of building a backlog.
        if (seq != gLCWBlurRequestSeq) return;
        UIImage *out = LCWRenderBlurredImage(source, v);
        dispatch_async(dispatch_get_main_queue(), ^{
            UIImageView *strongView = weakView;
            if (!strongView) return;
            if ([objc_getAssociatedObject(strongView, &kLCWBlurTokenKey) unsignedIntegerValue] != token) return;
            if (strongView.image != out) strongView.image = out;
        });
    });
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

    CGFloat darken = MAX(0.0, MIN(1.0, LCWNumber(LCWPrefDarken, 0.0)));
    self.dimView.alpha = darken;
    self.dimView.hidden = (darken <= 0.001);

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

// Weak reference to the surface that actually displays the wallpaper, used by the
// settings preview to match the real home-window aspect ratio (iPad rotation and
// Split View change it dynamically).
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
    self.dimOverlay.alpha = darken;
    self.dimOverlay.hidden = (darken <= 0.001);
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
    });
}
