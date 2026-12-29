//
//  CodaListenBrainz.m
//  ListenBrainz scrobbling dylib for official Coda (iOS, arm64, min iOS 16).
//
//  Injection is the same mechanism as meizijiu-18/CodaTweak: a self-signed
//  dylib placed in Payload/CodaIOS.app/Frameworks and loaded via
//  LC_LOAD_DYLIB. It does NOT depend on the Coda JS plugin system.
//
//  How it works:
//    - Swizzles -[MPNowPlayingInfoCenter setNowPlayingInfo:] and also polls
//      [MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo once a second.
//      This sees every source Coda plays (NetEase, QQ, Qishui, ...), because
//      Coda itself feeds its current track to the system Now Playing center.
//    - Caches the real song title from the metadata write, so lyric-line
//      overwrites of the title do not break track identity/scrobbling.
//    - Sends playing_now on real playback start and submits a single listen
//      once the threshold (min(duration * percent, 240s)) is reached, or
//      queues it for retry if offline.
//    - Adds a small draggable ListenBrainz-logo floating button in a
//      passthrough UIWindow; tap it to configure token/options and
//      view/copy/clear logs.
//

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <MediaPlayer/MediaPlayer.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <math.h>

static NSString * const kLBVersion = @"1.6.0";
static NSString * const kLBClientName = @"coda-listenbrainz-tweak";

static NSString * const kLBTokenKey = @"CodaLBToken";
static NSString * const kLBUserNameKey = @"CodaLBUserName";
static NSString * const kLBEnabledKey = @"CodaLBEnabled";
static NSString * const kLBPlayingNowKey = @"CodaLBPlayingNowEnabled";
static NSString * const kLBThresholdKey = @"CodaLBThresholdPercent";
static NSString * const kLBLogEnabledKey = @"CodaLBLogEnabled";
static NSString * const kLBShowFloatingButtonKey = @"CodaLBShowFloatingButton";
static NSString * const kLBPillCenterXKey = @"CodaLBPillCenterX";
static NSString * const kLBPillCenterYKey = @"CodaLBPillCenterY";
static NSString * const kLBPendingKey = @"CodaLBPendingListens";
static NSString * const kLBLogLinesKey = @"CodaLBLogLines";

static NSString * const kLBLogChangedNotification = @"CodaLBLogDidChangeNotification";
static NSString * const kLBStateChangedNotification = @"CodaLBStateDidChangeNotification";
static NSString * const kLBSettingsClosedNotification = @"CodaLBSettingsDidCloseNotification";

static NSString * const kLBAPIBase = @"https://api.listenbrainz.org";
static const NSUInteger kLBMaxLogLines = 300;
static const NSUInteger kLBMaxPending = 80;

static void *gOrigSetNowPlayingInfo = NULL;
static BOOL gHasSeenPlayback = NO;

static NSString *LBString(id value) {
    if ([value isKindOfClass:[NSString class]]) return (NSString *)value;
    if ([value isKindOfClass:[NSNumber class]]) return [(NSNumber *)value stringValue];
    return @"";
}

static double LBDouble(id value) {
    if ([value isKindOfClass:[NSNumber class]]) return [(NSNumber *)value doubleValue];
    if ([value isKindOfClass:[NSString class]]) return [(NSString *)value doubleValue];
    return 0.0;
}

static NSString *LBTimeStamp(void) {
    static NSDateFormatter *fmt = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        fmt = [[NSDateFormatter alloc] init];
        fmt.dateFormat = @"HH:mm:ss";
        fmt.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    });
    return [fmt stringFromDate:[NSDate date]];
}

static double LBNow(void) {
    return [[NSDate date] timeIntervalSince1970];
}

#pragma mark - Track state

@interface CodaLBTrackState : NSObject
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *artist;
@property (nonatomic, copy) NSString *album;
@property (nonatomic, copy) NSString *lastRawTitle;
@property (nonatomic, copy) NSString *lastLoggedLyricTitle;
@property (nonatomic) double duration;
@property (nonatomic) double lastElapsed;
@property (nonatomic) double lastObservedAt;
@property (nonatomic) double lastRate;
@property (nonatomic) double lastProgressAt;
@property (nonatomic) double listenedSeconds;
@property (nonatomic) double startedAt;
@property (nonatomic) NSInteger listenedAt;
@property (nonatomic) BOOL confirmed;
@property (nonatomic) BOOL playingNowSent;
@property (nonatomic) BOOL submitted;
@property (nonatomic) BOOL missingTokenLogged;
@end

@implementation CodaLBTrackState
@end

#pragma mark - Floating button / overlay window

@interface CodaLBGlassIconView : UIView
@property (nonatomic, strong) UIColor *statusColor;
@end

@implementation CodaLBGlassIconView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.opaque = NO;
        self.userInteractionEnabled = NO;
        self.contentMode = UIViewContentModeRedraw;
    }
    return self;
}

- (void)setStatusColor:(UIColor *)statusColor {
    _statusColor = statusColor;
    [self setNeedsDisplay];
}

- (void)drawRect:(CGRect)rect {
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return;

    // Official ListenBrainz mark (MetaBrainz logo, viewBox 27x30):
    // left half #353070, right half #eb743b.
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    CGFloat iconW = 21.0;
    CGFloat iconH = iconW * 30.0 / 27.0;
    CGFloat ox = (w - iconW) / 2.0;
    CGFloat oy = (h - iconH) / 2.0;
    CGFloat sx = iconW / 27.0;
    CGFloat sy = iconH / 30.0;

    CGContextSaveGState(ctx);
    CGContextSetShadowWithColor(ctx, CGSizeMake(0, 1.0), 2.5, [UIColor colorWithWhite:1.0 alpha:0.55].CGColor);
    UIBezierPath *left = [UIBezierPath bezierPath];
    [left moveToPoint:CGPointMake(ox + 13.0 * sx, oy + 1.0 * sy)];
    [left addLineToPoint:CGPointMake(ox + 1.0 * sx, oy + 8.0 * sy)];
    [left addLineToPoint:CGPointMake(ox + 1.0 * sx, oy + 22.0 * sy)];
    [left addLineToPoint:CGPointMake(ox + 13.0 * sx, oy + 29.0 * sy)];
    [left closePath];
    [[UIColor colorWithRed:0x35 / 255.0 green:0x30 / 255.0 blue:0x70 / 255.0 alpha:1.0] setFill];
    [left fill];

    UIBezierPath *right = [UIBezierPath bezierPath];
    [right moveToPoint:CGPointMake(ox + 14.0 * sx, oy + 1.0 * sy)];
    [right addLineToPoint:CGPointMake(ox + 26.0 * sx, oy + 8.0 * sy)];
    [right addLineToPoint:CGPointMake(ox + 26.0 * sx, oy + 22.0 * sy)];
    [right addLineToPoint:CGPointMake(ox + 14.0 * sx, oy + 29.0 * sy)];
    [right closePath];
    [[UIColor colorWithRed:0xeb / 255.0 green:0x74 / 255.0 blue:0x3b / 255.0 alpha:1.0] setFill];
    [right fill];
    CGContextRestoreGState(ctx);

    // Small status dot at the bottom-right: gray = not configured,
    // pink = configured, red = last request failed.
    CGFloat dotSize = 9.5;
    CGRect dotRect = CGRectMake(w - 18.0, h - 18.0, dotSize, dotSize);
    CGContextSaveGState(ctx);
    CGContextSetShadowWithColor(ctx, CGSizeMake(0, 1.0), 2.0, [UIColor colorWithWhite:0.0 alpha:0.25].CGColor);
    UIBezierPath *dot = [UIBezierPath bezierPathWithOvalInRect:dotRect];
    [[UIColor whiteColor] setFill];
    [dot fill];
    CGContextRestoreGState(ctx);
    UIBezierPath *inner = [UIBezierPath bezierPathWithOvalInRect:CGRectInset(dotRect, 1.6, 1.6)];
    [(self.statusColor ?: [UIColor grayColor]) setFill];
    [inner fill];
}

@end

@interface CodaLBGlassSheenView : UIView
@end

@implementation CodaLBGlassSheenView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.opaque = NO;
        self.userInteractionEnabled = NO;
        self.contentMode = UIViewContentModeRedraw;
    }
    return self;
}

- (void)drawRect:(CGRect)rect {
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return;
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    if (w <= 0 || h <= 0) return;
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();

    // Subtle outer edge so the glass button stays legible on white backgrounds.
    UIBezierPath *edge = [UIBezierPath bezierPathWithOvalInRect:CGRectInset(self.bounds, 0.5, 0.5)];
    UIColor *edgeColor = [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *traitCollection) {
        return traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark
            ? [UIColor colorWithWhite:1.0 alpha:0.26]
            : [UIColor colorWithWhite:0.0 alpha:0.10];
    }];
    [edgeColor setStroke];
    edge.lineWidth = 1.0;
    [edge stroke];

    // Iridescent specular rim: bright at top-left and bottom-right.
    CGContextSaveGState(ctx);
    UIBezierPath *rimPath = [UIBezierPath bezierPathWithOvalInRect:CGRectInset(self.bounds, 1.25, 1.25)];
    CGContextAddPath(ctx, rimPath.CGPath);
    CGContextSetLineWidth(ctx, 1.5);
    CGContextReplacePathWithStrokedPath(ctx);
    CGContextClip(ctx);
    NSArray *rimColors = @[
        (id)[UIColor colorWithWhite:1.0 alpha:0.96].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:0.20].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:0.70].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:0.12].CGColor
    ];
    CGGradientRef rimGrad = CGGradientCreateWithColors(space, (__bridge CFArrayRef)rimColors, NULL);
    if (rimGrad) {
        CGContextDrawLinearGradient(ctx, rimGrad, CGPointMake(0, 0), CGPointMake(w, h),
                                    kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation);
        CGGradientRelease(rimGrad);
    }
    CGContextRestoreGState(ctx);

    // Top-left liquid highlight.
    CGContextSaveGState(ctx);
    UIBezierPath *glossClip = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(w * 0.15, h * 0.075, w * 0.70, h * 0.36)];
    [glossClip addClip];
    NSArray *glossColors = @[
        (id)[UIColor colorWithWhite:1.0 alpha:0.62].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor
    ];
    CGGradientRef glossGrad = CGGradientCreateWithColors(space, (__bridge CFArrayRef)glossColors, NULL);
    if (glossGrad) {
        CGContextDrawLinearGradient(ctx, glossGrad,
                                    CGPointMake(w * 0.5, h * 0.06),
                                    CGPointMake(w * 0.5, h * 0.48), 0);
        CGGradientRelease(glossGrad);
    }
    CGContextRestoreGState(ctx);

    // Bottom refraction crescent.
    CGContextSaveGState(ctx);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithWhite:1.0 alpha:0.36].CGColor);
    CGContextSetLineWidth(ctx, 1.1);
    CGContextAddArc(ctx, w / 2.0, h / 2.0, w / 2.0 - 3.0, M_PI * 0.22, M_PI * 0.78, 0);
    CGContextStrokePath(ctx);
    CGContextRestoreGState(ctx);

    CGColorSpaceRelease(space);
}

@end

@interface CodaLBFloatingButton : UIButton <UIGestureRecognizerDelegate>
@property (nonatomic, copy) void (^onTap)(void);
@property (nonatomic, copy) void (^onMoved)(CGPoint center);
@property (nonatomic, strong) UIPanGestureRecognizer *pan;
@property (nonatomic) CGPoint dragStartCenter;
@property (nonatomic, strong) UIColor *statusColor;
@property (nonatomic, strong) UIVisualEffectView *glassView;
@property (nonatomic, strong) CodaLBGlassSheenView *sheenView;
@property (nonatomic, strong) CodaLBGlassIconView *iconView;
@end

@implementation CodaLBFloatingButton

+ (UIVisualEffect *)liquidGlassEffect {
    static UIVisualEffect *effect;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class glassClass = NSClassFromString(@"UIGlassEffect");
        if (glassClass) {
            @try {
                id obj = [[glassClass alloc] init];
                if ([obj isKindOfClass:[UIVisualEffect class]]) {
                    if ([obj respondsToSelector:NSSelectorFromString(@"setInteractive:")]) {
                        [obj setValue:@YES forKey:@"interactive"];
                    }
                    effect = (UIVisualEffect *)obj;
                }
            } @catch (__unused NSException *exception) {
                effect = nil;
            }
        }
        if (!effect) {
            effect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterial];
        }
    });
    return effect;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        _statusColor = [UIColor colorWithWhite:0.55 alpha:1.0];
        self.layer.shadowColor = [UIColor blackColor].CGColor;
        self.layer.shadowOpacity = 0.24;
        self.layer.shadowRadius = 9.0;
        self.layer.shadowOffset = CGSizeMake(0, 4);
        self.clipsToBounds = NO;
        self.accessibilityLabel = @"ListenBrainz";
        self.accessibilityHint = @"打开 ListenBrainz 播放上报设置";
        self.accessibilityTraits = UIAccessibilityTraitButton;
        [self addTarget:self action:@selector(handleTap) forControlEvents:UIControlEventTouchUpInside];

        UIVisualEffectView *glass = [[UIVisualEffectView alloc] initWithEffect:[[self class] liquidGlassEffect]];
        glass.userInteractionEnabled = NO;
        glass.clipsToBounds = YES;
        glass.layer.cornerCurve = kCACornerCurveCircular;
        BOOL nativeGlass = (NSClassFromString(@"UIGlassEffect") != nil &&
                            [glass.effect isKindOfClass:NSClassFromString(@"UIGlassEffect")]);
        UIView *tint = [[UIView alloc] initWithFrame:glass.contentView.bounds];
        tint.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        tint.backgroundColor = [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *traitCollection) {
            BOOL dark = traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark;
            if (dark) {
                return [UIColor colorWithRed:0.16 green:0.20 blue:0.30
                                       alpha:(nativeGlass ? 0.10 : 0.42)];
            }
            return [UIColor colorWithRed:0.90 green:0.94 blue:1.0
                                   alpha:(nativeGlass ? 0.06 : 0.24)];
        }];
        tint.userInteractionEnabled = NO;
        [glass.contentView addSubview:tint];
        [self addSubview:glass];
        self.glassView = glass;

        CodaLBGlassSheenView *sheen = [[CodaLBGlassSheenView alloc] initWithFrame:self.bounds];
        [self addSubview:sheen];
        self.sheenView = sheen;

        CodaLBGlassIconView *icon = [[CodaLBGlassIconView alloc] initWithFrame:self.bounds];
        icon.statusColor = _statusColor;
        [self addSubview:icon];
        self.iconView = icon;

        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
        pan.delegate = self;
        pan.cancelsTouchesInView = YES;
        [self addGestureRecognizer:pan];
        self.pan = pan;
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect bounds = self.bounds;
    self.glassView.frame = bounds;
    self.sheenView.frame = bounds;
    self.iconView.frame = bounds;
    CGFloat radius = bounds.size.width / 2.0;
    self.glassView.layer.cornerRadius = radius;
    self.layer.shadowPath = [UIBezierPath bezierPathWithOvalInRect:bounds].CGPath;
}

- (void)setStatusColor:(UIColor *)statusColor {
    _statusColor = statusColor;
    self.iconView.statusColor = statusColor;
}

- (void)handleTap {
    if (self.onTap) self.onTap();
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if (gestureRecognizer == self.pan) {
        CGPoint t = [self.pan translationInView:self.superview];
        return hypot(t.x, t.y) > 5.0;
    }
    return YES;
}

- (void)handlePan:(UIPanGestureRecognizer *)pan {
    UIView *parent = self.superview;
    if (!parent) return;
    if (pan.state == UIGestureRecognizerStateBegan) {
        self.dragStartCenter = self.center;
    } else if (pan.state == UIGestureRecognizerStateChanged) {
        CGPoint t = [pan translationInView:parent];
        CGPoint c = self.dragStartCenter;
        c.x += t.x;
        c.y += t.y;
        CGFloat half = self.bounds.size.width / 2.0;
        c.x = MAX(half, MIN(parent.bounds.size.width - half, c.x));
        c.y = MAX(half + 20.0, MIN(parent.bounds.size.height - half - 20.0, c.y));
        self.center = c;
    } else if (pan.state == UIGestureRecognizerStateEnded || pan.state == UIGestureRecognizerStateCancelled) {
        if (self.onMoved) self.onMoved(self.center);
    }
}

@end

@interface CodaLBOverlayWindow : UIWindow
@property (nonatomic, weak) CodaLBFloatingButton *button;
@end

@implementation CodaLBOverlayWindow

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.hidden || !self.button || self.button.hidden) return nil;
    CodaLBFloatingButton *button = self.button;
    CGPoint p = [button convertPoint:point fromView:self];
    CGRect hit = CGRectInset(button.bounds, -8.0, -8.0);
    if (CGRectContainsPoint(hit, p)) {
        UIView *v = [button hitTest:p withEvent:event];
        return v ?: button;
    }
    return nil;
}

@end

#pragma mark - Manager interface

@interface CodaLBSettingsHost : NSObject
+ (UIViewController *)makeController;
@end

@interface CodaLBManager : NSObject <UIGestureRecognizerDelegate>
+ (instancetype)shared;
- (void)start;
- (void)observeInfo:(NSDictionary *)info;
- (BOOL)isEnabled;
- (BOOL)playingNowEnabled;
- (BOOL)logEnabled;
- (BOOL)showFloatingButton;
- (double)thresholdPercent;
- (NSString *)token;
- (NSString *)userName;
- (void)setEnabled:(BOOL)enabled;
- (void)setPlayingNowEnabled:(BOOL)enabled;
- (void)setLogEnabled:(BOOL)enabled;
- (void)setShowFloatingButton:(BOOL)show;
- (void)setThresholdPercent:(double)percent;
- (void)validateAndSaveToken:(NSString *)token completion:(void (^)(BOOL ok, NSString *message))completion;
- (NSString *)statusText;
- (NSString *)logsText;
- (void)clearLogs;
- (void)openSettings;
- (void)settingsDidClose;
- (void)noteMenuHookMessage:(NSString *)message;
@end

#pragma mark - Settings view controller

@interface CodaLBSettingsViewController : UIViewController <UITextFieldDelegate>
@property (nonatomic, strong) UIScrollView *scrollView;
@property (nonatomic, strong) UIStackView *stackView;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UITextField *tokenField;
@property (nonatomic, strong) UIButton *showTokenButton;
@property (nonatomic, strong) UIButton *saveTokenButton;
@property (nonatomic, strong) UISwitch *enabledSwitch;
@property (nonatomic, strong) UISwitch *playingNowSwitch;
@property (nonatomic, strong) UISwitch *showFloatingSwitch;
@property (nonatomic, strong) UISwitch *logSwitch;
@property (nonatomic, strong) UITextField *thresholdField;
@property (nonatomic, strong) UITextView *logView;
@property (nonatomic, strong) NSTimer *refreshTimer;
@end

@implementation CodaLBSettingsViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"ListenBrainz 播放上报";
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                      target:self
                                                      action:@selector(closeTapped)];

    UIScrollView *scroll = [[UIScrollView alloc] init];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.keyboardDismissMode = UIScrollViewKeyboardDismissModeInteractive;
    [self.view addSubview:scroll];
    self.scrollView = scroll;

    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 12.0;
    stack.layoutMargins = UIEdgeInsetsMake(16, 16, 32, 16);
    stack.layoutMarginsRelativeArrangement = YES;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:stack];
    self.stackView = stack;

    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor],
        [stack.leadingAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.trailingAnchor],
    ]];

    // Status card
    [stack addArrangedSubview:[self sectionLabel:@"状态"]];
    UIView *statusBox = [[UIView alloc] init];
    statusBox.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    statusBox.layer.cornerRadius = 12.0;
    statusBox.layer.masksToBounds = YES;
    UILabel *status = [[UILabel alloc] init];
    status.translatesAutoresizingMaskIntoConstraints = NO;
    status.numberOfLines = 0;
    status.font = [UIFont monospacedSystemFontOfSize:12.5 weight:UIFontWeightRegular];
    status.textColor = [UIColor labelColor];
    [statusBox addSubview:status];
    [NSLayoutConstraint activateConstraints:@[
        [status.topAnchor constraintEqualToAnchor:statusBox.topAnchor constant:12],
        [status.bottomAnchor constraintEqualToAnchor:statusBox.bottomAnchor constant:-12],
        [status.leadingAnchor constraintEqualToAnchor:statusBox.leadingAnchor constant:12],
        [status.trailingAnchor constraintEqualToAnchor:statusBox.trailingAnchor constant:-12],
    ]];
    self.statusLabel = status;
    [stack addArrangedSubview:statusBox];

    // Token card
    [stack addArrangedSubview:[self sectionLabel:@"ListenBrainz 账号"]];

    UIStackView *tokenCard = [[UIStackView alloc] init];
    tokenCard.axis = UILayoutConstraintAxisVertical;
    tokenCard.spacing = 10.0;
    tokenCard.layoutMargins = UIEdgeInsetsMake(12, 12, 12, 12);
    tokenCard.layoutMarginsRelativeArrangement = YES;
    tokenCard.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    tokenCard.layer.cornerRadius = 12.0;
    tokenCard.layer.masksToBounds = YES;

    UILabel *tokenHint = [[UILabel alloc] init];
    tokenHint.text = @"在 listenbrainz.org/settings 的 User token 一栏获取。Token 仅保存在本机 Coda 的用户配置中。";
    tokenHint.numberOfLines = 0;
    tokenHint.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    tokenHint.textColor = [UIColor secondaryLabelColor];
    [tokenCard addArrangedSubview:tokenHint];

    UIStackView *tokenRow = [[UIStackView alloc] init];
    tokenRow.axis = UILayoutConstraintAxisHorizontal;
    tokenRow.spacing = 8.0;
    tokenRow.alignment = UIStackViewAlignmentCenter;

    UITextField *tokenField = [[UITextField alloc] init];
    tokenField.borderStyle = UITextBorderStyleRoundedRect;
    tokenField.placeholder = @"粘贴 User Token";
    tokenField.font = [UIFont monospacedSystemFontOfSize:13 weight:UIFontWeightRegular];
    tokenField.secureTextEntry = YES;
    tokenField.autocapitalizationType = UITextAutocapitalizationTypeNone;
    tokenField.autocorrectionType = UITextAutocorrectionTypeNo;
    tokenField.spellCheckingType = UITextSpellCheckingTypeNo;
    tokenField.clearButtonMode = UITextFieldViewModeWhileEditing;
    tokenField.delegate = self;
    tokenField.text = [[CodaLBManager shared] token];
    tokenField.inputAccessoryView = [self keyboardToolbar];
    [tokenRow addArrangedSubview:tokenField];
    self.tokenField = tokenField;

    UIButton *showBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [showBtn setTitle:@"显示" forState:UIControlStateNormal];
    showBtn.titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
    [showBtn addTarget:self action:@selector(toggleTokenVisibility) forControlEvents:UIControlEventTouchUpInside];
    [showBtn setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [tokenRow addArrangedSubview:showBtn];
    self.showTokenButton = showBtn;
    [tokenCard addArrangedSubview:tokenRow];

    UIButton *saveBtn = [self actionButtonWithTitle:@"校验并保存 Token" color:[UIColor colorWithRed:0.949 green:0.302 blue:0.620 alpha:1.0]];
    [saveBtn addTarget:self action:@selector(saveTokenTapped) forControlEvents:UIControlEventTouchUpInside];
    self.saveTokenButton = saveBtn;
    [tokenCard addArrangedSubview:saveBtn];
    [stack addArrangedSubview:tokenCard];

    // Options card
    [stack addArrangedSubview:[self sectionLabel:@"上报设置"]];
    UIStackView *optionsCard = [[UIStackView alloc] init];
    optionsCard.axis = UILayoutConstraintAxisVertical;
    optionsCard.spacing = 12.0;
    optionsCard.layoutMargins = UIEdgeInsetsMake(12, 12, 12, 12);
    optionsCard.layoutMarginsRelativeArrangement = YES;
    optionsCard.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    optionsCard.layer.cornerRadius = 12.0;
    optionsCard.layer.masksToBounds = YES;

    UISwitch *enabledSwitch = [[UISwitch alloc] init];
    enabledSwitch.onTintColor = [UIColor colorWithRed:0.949 green:0.302 blue:0.620 alpha:1.0];
    enabledSwitch.on = [[CodaLBManager shared] isEnabled];
    [enabledSwitch addTarget:self action:@selector(enabledChanged:) forControlEvents:UIControlEventValueChanged];
    self.enabledSwitch = enabledSwitch;
    [optionsCard addArrangedSubview:[self rowWithTitle:@"启用自动上报" control:enabledSwitch]];

    UISwitch *nowSwitch = [[UISwitch alloc] init];
    nowSwitch.onTintColor = enabledSwitch.onTintColor;
    nowSwitch.on = [[CodaLBManager shared] playingNowEnabled];
    [nowSwitch addTarget:self action:@selector(playingNowChanged:) forControlEvents:UIControlEventValueChanged];
    self.playingNowSwitch = nowSwitch;
    [optionsCard addArrangedSubview:[self rowWithTitle:@"开始播放时发送 playing_now" control:nowSwitch]];

    UISwitch *showFloatingSwitch = [[UISwitch alloc] init];
    showFloatingSwitch.onTintColor = enabledSwitch.onTintColor;
    showFloatingSwitch.on = [[CodaLBManager shared] showFloatingButton];
    [showFloatingSwitch addTarget:self action:@selector(showFloatingChanged:) forControlEvents:UIControlEventValueChanged];
    self.showFloatingSwitch = showFloatingSwitch;
    [optionsCard addArrangedSubview:[self rowWithTitle:@"显示悬浮球（关闭后可从 Coda 设置页的 ListenBrainz 进入）" control:showFloatingSwitch]];

    UISwitch *logSwitch = [[UISwitch alloc] init];
    logSwitch.onTintColor = enabledSwitch.onTintColor;
    logSwitch.on = [[CodaLBManager shared] logEnabled];
    [logSwitch addTarget:self action:@selector(logChanged:) forControlEvents:UIControlEventValueChanged];
    self.logSwitch = logSwitch;
    [optionsCard addArrangedSubview:[self rowWithTitle:@"记录调试日志" control:logSwitch]];

    UIStackView *thresholdRow = [[UIStackView alloc] init];
    thresholdRow.axis = UILayoutConstraintAxisHorizontal;
    thresholdRow.spacing = 8.0;
    thresholdRow.alignment = UIStackViewAlignmentCenter;
    UILabel *thLabel = [[UILabel alloc] init];
    thLabel.text = @"上报门槛 (%)";
    thLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    thLabel.numberOfLines = 0;
    [thresholdRow addArrangedSubview:thLabel];
    UITextField *thField = [[UITextField alloc] init];
    thField.borderStyle = UITextBorderStyleRoundedRect;
    thField.keyboardType = UIKeyboardTypeNumberPad;
    thField.textAlignment = NSTextAlignmentCenter;
    thField.font = [UIFont monospacedDigitSystemFontOfSize:16 weight:UIFontWeightRegular];
    thField.text = [NSString stringWithFormat:@"%.0f", [[CodaLBManager shared] thresholdPercent]];
    thField.delegate = self;
    thField.inputAccessoryView = [self keyboardToolbar];
    [thField.widthAnchor constraintEqualToConstant:64.0].active = YES;
    [thField addTarget:self action:@selector(thresholdEditingChanged:) forControlEvents:UIControlEventEditingChanged];
    [thresholdRow addArrangedSubview:thField];
    self.thresholdField = thField;
    [optionsCard addArrangedSubview:thresholdRow];

    UILabel *thHint = [[UILabel alloc] init];
    thHint.text = @"达到 min(曲长 × 百分比, 240 秒) 时提交单条收听记录；播完或达到门槛即上报。";
    thHint.numberOfLines = 0;
    thHint.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    thHint.textColor = [UIColor secondaryLabelColor];
    [optionsCard addArrangedSubview:thHint];
    [stack addArrangedSubview:optionsCard];

    // Log card
    [stack addArrangedSubview:[self sectionLabel:@"调试日志"]];
    UIStackView *logCard = [[UIStackView alloc] init];
    logCard.axis = UILayoutConstraintAxisVertical;
    logCard.spacing = 8.0;
    logCard.layoutMargins = UIEdgeInsetsMake(12, 12, 12, 12);
    logCard.layoutMarginsRelativeArrangement = YES;
    logCard.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    logCard.layer.cornerRadius = 12.0;
    logCard.layer.masksToBounds = YES;

    UITextView *logView = [[UITextView alloc] init];
    logView.editable = NO;
    logView.selectable = YES;
    logView.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    logView.backgroundColor = [UIColor tertiarySystemGroupedBackgroundColor];
    logView.layer.cornerRadius = 8.0;
    logView.textContainerInset = UIEdgeInsetsMake(8, 8, 8, 8);
    logView.text = [[CodaLBManager shared] logsText];
    [logView.heightAnchor constraintEqualToConstant:280.0].active = YES;
    self.logView = logView;
    [logCard addArrangedSubview:logView];

    UIStackView *logBtns = [[UIStackView alloc] init];
    logBtns.axis = UILayoutConstraintAxisHorizontal;
    logBtns.spacing = 8.0;
    logBtns.distribution = UIStackViewDistributionFillEqually;
    [logBtns addArrangedSubview:[self smallButtonWithTitle:@"刷新" action:@selector(refreshLogTapped)]];
    [logBtns addArrangedSubview:[self smallButtonWithTitle:@"复制日志" action:@selector(copyLogTapped)]];
    [logBtns addArrangedSubview:[self smallButtonWithTitle:@"清空日志" action:@selector(clearLogTapped)]];
    [logCard addArrangedSubview:logBtns];
    [stack addArrangedSubview:logCard];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(logChangedNotification:)
                                                 name:kLBLogChangedNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(stateChangedNotification:)
                                                 name:kLBStateChangedNotification
                                               object:nil];
    [self refreshUI];
}

- (void)dealloc {
    [self.refreshTimer invalidate];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (UILabel *)sectionLabel:(NSString *)text {
    UILabel *l = [[UILabel alloc] init];
    l.text = text;
    l.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    l.textColor = [UIColor secondaryLabelColor];
    l.accessibilityTraits = UIAccessibilityTraitHeader;
    return l;
}

- (UIView *)rowWithTitle:(NSString *)title control:(UIView *)control {
    UIStackView *row = [[UIStackView alloc] init];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = 10.0;
    UILabel *l = [[UILabel alloc] init];
    l.text = title;
    l.numberOfLines = 0;
    l.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    [l setContentHuggingPriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [l setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [row addArrangedSubview:l];
    [row addArrangedSubview:control];
    [control setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    return row;
}

- (UIButton *)actionButtonWithTitle:(NSString *)title color:(UIColor *)color {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    b.backgroundColor = color;
    b.layer.cornerRadius = 10.0;
    b.translatesAutoresizingMaskIntoConstraints = NO;
    [b.heightAnchor constraintEqualToConstant:44.0].active = YES;
    return b;
}

- (UIButton *)smallButtonWithTitle:(NSString *)title action:(SEL)action {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
    b.backgroundColor = [UIColor tertiarySystemGroupedBackgroundColor];
    b.layer.cornerRadius = 8.0;
    [b.heightAnchor constraintEqualToConstant:36.0].active = YES;
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (UIView *)keyboardToolbar {
    UIToolbar *tb = [[UIToolbar alloc] initWithFrame:CGRectMake(0, 0, 0, 44)];
    tb.items = @[
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:nil],
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(dismissKeyboard)],
    ];
    [tb sizeToFit];
    return tb;
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self.refreshTimer invalidate];
    self.refreshTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                         target:self
                                                       selector:@selector(refreshUI)
                                                       userInfo:nil
                                                        repeats:YES];
    [self refreshUI];
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    [self.refreshTimer invalidate];
    self.refreshTimer = nil;
    if (self.navigationController.isBeingDismissed ||
        self.navigationController.presentingViewController == nil ||
        self.isMovingFromParentViewController) {
        [[NSNotificationCenter defaultCenter] postNotificationName:kLBSettingsClosedNotification object:nil];
    }
}

- (void)refreshUI {
    NSString *status = [[CodaLBManager shared] statusText];
    if (![self.statusLabel.text isEqualToString:status]) self.statusLabel.text = status;
    self.showFloatingSwitch.on = [[CodaLBManager shared] showFloatingButton];
    NSString *logs = [[CodaLBManager shared] logsText];
    if (![self.logView.text isEqualToString:logs]) {
        self.logView.text = logs;
        if (logs.length > 0) {
            NSRange end = NSMakeRange(logs.length, 0);
            [self.logView scrollRangeToVisible:end];
        }
    }
}

- (void)refreshLogTapped {
    [self refreshUI];
}

- (void)copyLogTapped {
    NSString *logs = [[CodaLBManager shared] logsText];
    if (logs.length == 0) logs = @"（暂无日志）";
    [UIPasteboard generalPasteboard].string = logs;
    [self flashToast:@"日志已复制到剪贴板"];
}

- (void)clearLogTapped {
    [[CodaLBManager shared] clearLogs];
    [self refreshUI];
}

- (void)flashToast:(NSString *)text {
    UILabel *toast = [[UILabel alloc] init];
    toast.text = text;
    toast.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    toast.textColor = [UIColor whiteColor];
    toast.backgroundColor = [UIColor colorWithWhite:0 alpha:0.78];
    toast.layer.cornerRadius = 12.0;
    toast.layer.masksToBounds = YES;
    toast.textAlignment = NSTextAlignmentCenter;
    toast.numberOfLines = 0;
    toast.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:toast];
    [NSLayoutConstraint activateConstraints:@[
        [toast.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [toast.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-24],
        [toast.widthAnchor constraintLessThanOrEqualToConstant:260],
        [toast.heightAnchor constraintGreaterThanOrEqualToConstant:36],
    ]];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [toast removeFromSuperview];
    });
}

- (void)closeTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)dismissKeyboard {
    [self.view endEditing:YES];
    [self commitThreshold];
}

- (void)toggleTokenVisibility {
    NSString *text = self.tokenField.text;
    self.tokenField.secureTextEntry = !self.tokenField.secureTextEntry;
    self.tokenField.text = text;
    [self.showTokenButton setTitle:self.tokenField.secureTextEntry ? @"显示" : @"隐藏" forState:UIControlStateNormal];
}

- (void)saveTokenTapped {
    [self.view endEditing:YES];
    [self commitThreshold];
    NSString *token = self.tokenField.text ?: @"";
    self.saveTokenButton.enabled = NO;
    [self.saveTokenButton setTitle:@"校验中…" forState:UIControlStateNormal];
    __weak typeof(self) weakSelf = self;
    [[CodaLBManager shared] validateAndSaveToken:token completion:^(BOOL ok, NSString *message) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            self.saveTokenButton.enabled = YES;
            [self.saveTokenButton setTitle:@"校验并保存 Token" forState:UIControlStateNormal];
            self.tokenField.text = [[CodaLBManager shared] token];
            UIAlertController *alert = [UIAlertController
                alertControllerWithTitle:(ok ? @"保存成功" : @"校验失败")
                                 message:message ?: @""
                          preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
            [self presentViewController:alert animated:YES completion:nil];
            [self refreshUI];
        });
    }];
}

- (void)enabledChanged:(UISwitch *)sender {
    [[CodaLBManager shared] setEnabled:sender.isOn];
    [self refreshUI];
}

- (void)playingNowChanged:(UISwitch *)sender {
    [[CodaLBManager shared] setPlayingNowEnabled:sender.isOn];
    [self refreshUI];
}

- (void)showFloatingChanged:(UISwitch *)sender {
    [[CodaLBManager shared] setShowFloatingButton:sender.isOn];
    [self refreshUI];
}

- (void)logChanged:(UISwitch *)sender {
    [[CodaLBManager shared] setLogEnabled:sender.isOn];
    [self refreshUI];
}

- (void)thresholdEditingChanged:(UITextField *)sender {
    // Clamp only on end editing / Done; avoid fighting the user while typing.
}

- (void)commitThreshold {
    NSString *raw = self.thresholdField.text ?: @"";
    double value = [raw doubleValue];
    if (!(value > 0)) value = 50.0;
    value = MAX(1.0, MIN(100.0, value));
    self.thresholdField.text = [NSString stringWithFormat:@"%.0f", value];
    [[CodaLBManager shared] setThresholdPercent:value];
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [textField resignFirstResponder];
    return NO;
}

- (void)textFieldDidEndEditing:(UITextField *)textField {
    if (textField == self.thresholdField) [self commitThreshold];
}

- (void)logChangedNotification:(NSNotification *)note {
    [self refreshUI];
}

- (void)stateChangedNotification:(NSNotification *)note {
    [self refreshUI];
}

@end

#pragma mark - Manager implementation

@interface CodaLBManager ()
@property (nonatomic, strong) CodaLBTrackState *currentTrack;
@property (nonatomic, strong) CodaLBOverlayWindow *overlayWindow;
@property (nonatomic, weak) UIViewController *settingsNav;
@property (nonatomic, copy) NSString *lastError;
- (void)tick;
- (void)appDidBecomeActive:(NSNotification *)note;
- (void)appDidEnterBackground:(NSNotification *)note;
- (NSString *)appStateLabel;
- (void)creditCurrentTrackUpToNow;
- (void)settingsClosedNotification:(NSNotification *)note;
- (void)settingsDidClose;
- (void)checkSettingsDismissed;
- (void)ensureThreeFingerGesture;
- (void)handleThreeFingerLongPress:(UILongPressGestureRecognizer *)recognizer;
- (void)updateFloatingButtonVisibility;
- (void)refreshSettingsEntry;
- (UIViewController *)findSettingsViewController;
- (UIViewController *)findSettingsViewControllerIn:(UIViewController *)vc depth:(NSInteger)depth;
- (BOOL)isSettingsPageViewController:(UIViewController *)vc;
- (void)collectSettingsMatchesInView:(UIView *)view remaining:(NSUInteger *)remaining found:(NSMutableSet<NSString *> *)found;
- (UINavigationBar *)findVisibleSettingsNavBar;
- (UINavigationBar *)findSettingsNavBarInView:(UIView *)view depth:(NSInteger)depth;
- (void)addFallbackSettingsEntryToNavBar:(UINavigationBar *)bar;
- (void)removeFallbackSettingsEntryButtons;
- (void)removeTaggedView:(NSInteger)tag inView:(UIView *)view;
- (void)settingsEntryTapped:(id)sender;
- (void)log:(NSString *)format, ...;
- (void)logError:(NSString *)format, ...;
- (void)appendLog:(NSString *)message isError:(BOOL)isError;
- (void)postStateChange;
- (void)updateFloatingButtonAppearance;
- (void)ensureOverlay;
- (CGPoint)clampedPillCenter:(CGPoint)c inBounds:(CGRect)b;
- (void)clampFloatingPillIfNeeded;
- (void)floatingButtonMovedToCenter:(CGPoint)center;
- (UIWindowScene *)activeWindowScene;
- (UIViewController *)topPresentingViewController;
- (void)finishCurrentTrackWithReason:(NSString *)reason;
- (double)thresholdSecondsForTrack:(CodaLBTrackState *)track;
- (void)sendPlayingNowIfNeededForTrack:(CodaLBTrackState *)track;
- (void)maybeSubmitCurrentTrack;
- (NSDictionary *)itemForTrack:(CodaLBTrackState *)track playedNow:(BOOL)playedNow listenedAt:(NSInteger)listenedAt;
- (void)submitListenType:(NSString *)type
                    item:(NSDictionary *)item
                   label:(NSString *)label
                isSingle:(BOOL)isSingle
       enqueueOnFailure:(BOOL)enqueueOnFailure
              completion:(void (^)(BOOL ok, NSString *detail))completion;
- (void)enqueuePendingItem:(NSDictionary *)item label:(NSString *)label;
- (NSString *)labelForPendingItem:(NSDictionary *)item;
- (void)flushPendingQueue;
@end

@implementation CodaLBManager {
    BOOL _started;
    BOOL _settingsOpen;
    BOOL _fallbackEntryAdded;
    BOOL _flushingPending;
    double _lastFlushAttempt;
    NSMutableArray<NSString *> *_logLines;
    NSMutableArray<NSDictionary *> *_pendingQueue;
    NSURLSession *_session;
    NSTimer *_timer;
}

+ (instancetype)shared {
    static CodaLBManager *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[CodaLBManager alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
        [d registerDefaults:@{
            kLBEnabledKey: @YES,
            kLBPlayingNowKey: @YES,
            kLBLogEnabledKey: @YES,
            kLBShowFloatingButtonKey: @YES,
            kLBThresholdKey: @50,
        }];
        _logLines = [NSMutableArray arrayWithArray:[d arrayForKey:kLBLogLinesKey] ?: @[]];
        if (_logLines.count > kLBMaxLogLines) {
            [_logLines removeObjectsInRange:NSMakeRange(0, _logLines.count - kLBMaxLogLines)];
        }
        _pendingQueue = [NSMutableArray arrayWithArray:[d arrayForKey:kLBPendingKey] ?: @[]];
        if (_pendingQueue.count > kLBMaxPending) {
            [_pendingQueue removeObjectsInRange:NSMakeRange(0, _pendingQueue.count - kLBMaxPending)];
        }
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration defaultSessionConfiguration];
        cfg.timeoutIntervalForRequest = 15.0;
        cfg.timeoutIntervalForResource = 25.0;
        cfg.HTTPAdditionalHeaders = @{@"Accept": @"application/json"};
        _session = [NSURLSession sessionWithConfiguration:cfg];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(appDidBecomeActive:)
                                                     name:UIApplicationDidBecomeActiveNotification
                                                   object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(appDidEnterBackground:)
                                                     name:UIApplicationDidEnterBackgroundNotification
                                                   object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(settingsClosedNotification:)
                                                     name:kLBSettingsClosedNotification
                                                   object:nil];
    }
    return self;
}

- (void)dealloc {
    [_timer invalidate];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

#pragma mark Settings values

- (BOOL)isEnabled {
    return [[NSUserDefaults standardUserDefaults] boolForKey:kLBEnabledKey];
}

- (BOOL)playingNowEnabled {
    return [[NSUserDefaults standardUserDefaults] boolForKey:kLBPlayingNowKey];
}

- (BOOL)logEnabled {
    return [[NSUserDefaults standardUserDefaults] boolForKey:kLBLogEnabledKey];
}

- (BOOL)showFloatingButton {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    if ([d objectForKey:kLBShowFloatingButtonKey] == nil) return YES;
    return [d boolForKey:kLBShowFloatingButtonKey];
}

- (double)thresholdPercent {
    double v = [[NSUserDefaults standardUserDefaults] doubleForKey:kLBThresholdKey];
    if (!(v > 0)) v = 50.0;
    return MAX(1.0, MIN(100.0, v));
}

- (NSString *)token {
    NSString *t = [[NSUserDefaults standardUserDefaults] stringForKey:kLBTokenKey];
    return t ?: @"";
}

- (NSString *)userName {
    NSString *u = [[NSUserDefaults standardUserDefaults] stringForKey:kLBUserNameKey];
    return u ?: @"";
}

- (void)setEnabled:(BOOL)enabled {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    BOOL old = [d boolForKey:kLBEnabledKey];
    [d setBool:enabled forKey:kLBEnabledKey];
    if (old != enabled) {
        [self appendLog:(enabled ? @"自动上报已开启" : @"自动上报已关闭") isError:NO];
        if (enabled) {
            if (self.currentTrack && self.currentTrack.confirmed) {
                [self sendPlayingNowIfNeededForTrack:self.currentTrack];
                [self maybeSubmitCurrentTrack];
            }
            [self flushPendingQueue];
        }
        [self updateFloatingButtonAppearance];
        [self postStateChange];
    }
}

- (void)setPlayingNowEnabled:(BOOL)enabled {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    BOOL old = [d boolForKey:kLBPlayingNowKey];
    [d setBool:enabled forKey:kLBPlayingNowKey];
    if (old != enabled) {
        [self appendLog:(enabled ? @"playing_now 已开启" : @"playing_now 已关闭（仅结束时上报）") isError:NO];
        if (enabled && self.currentTrack && self.currentTrack.confirmed && !self.currentTrack.playingNowSent) {
            [self sendPlayingNowIfNeededForTrack:self.currentTrack];
        }
    }
}

- (void)setLogEnabled:(BOOL)enabled {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    BOOL old = [d boolForKey:kLBLogEnabledKey];
    [d setBool:enabled forKey:kLBLogEnabledKey];
    if (old != enabled) {
        if (enabled) {
            [self appendLog:@"调试日志记录已开启" isError:NO];
        } else {
            NSLog(@"[CodaLB] 调试日志记录已关闭");
        }
    }
    [self postStateChange];
}

- (void)setShowFloatingButton:(BOOL)show {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    BOOL old = [self showFloatingButton];
    [d setBool:show forKey:kLBShowFloatingButtonKey];
    if (old != show) {
        [self appendLog:(show ? @"悬浮球已显示" : @"悬浮球已隐藏（可从 Coda 设置页的 ListenBrainz 进入）") isError:NO];
        [self updateFloatingButtonVisibility];
        [self postStateChange];
    }
}

- (void)setThresholdPercent:(double)percent {
    double clamped = MAX(1.0, MIN(100.0, percent));
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    double old = [self thresholdPercent];
    [d setDouble:clamped forKey:kLBThresholdKey];
    if (fabs(old - clamped) > 0.01) {
        [self appendLog:[NSString stringWithFormat:@"上报门槛已设为 %.0f%%", clamped] isError:NO];
    }
    [self postStateChange];
}

#pragma mark Logging

- (void)log:(NSString *)format, ... {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    [self appendLog:message isError:NO];
}

- (void)logError:(NSString *)format, ... {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    [self appendLog:message isError:YES];
}

- (void)noteMenuHookMessage:(NSString *)message {
    if (message.length == 0) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self appendLog:message isError:NO];
    });
}

- (void)appendLog:(NSString *)message isError:(BOOL)isError {
    if (![NSThread isMainThread]) {
        NSString *copy = [message copy];
        dispatch_async(dispatch_get_main_queue(), ^{
            [self appendLog:copy isError:isError];
        });
        return;
    }
    NSString *line = [NSString stringWithFormat:@"[%@] %@%@", LBTimeStamp(), isError ? @"❌ " : @"", message];
    NSLog(@"[CodaLB] %@", line);
    if (![self logEnabled]) return;
    [_logLines addObject:line];
    if (_logLines.count > kLBMaxLogLines) {
        [_logLines removeObjectsInRange:NSMakeRange(0, _logLines.count - kLBMaxLogLines)];
    }
    [[NSUserDefaults standardUserDefaults] setObject:[_logLines copy] forKey:kLBLogLinesKey];
    [[NSNotificationCenter defaultCenter] postNotificationName:kLBLogChangedNotification object:nil];
}

- (NSString *)logsText {
    if (![NSThread isMainThread]) {
        __block NSString *text = nil;
        dispatch_sync(dispatch_get_main_queue(), ^{
            text = [[CodaLBManager shared] logsText];
        });
        return text ?: @"";
    }
    return [_logLines componentsJoinedByString:@"\n"];
}

- (void)clearLogs {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self clearLogs]; });
        return;
    }
    [_logLines removeAllObjects];
    [[NSUserDefaults standardUserDefaults] setObject:@[] forKey:kLBLogLinesKey];
    [[NSNotificationCenter defaultCenter] postNotificationName:kLBLogChangedNotification object:nil];
}

- (void)postStateChange {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self postStateChange]; });
        return;
    }
    [[NSNotificationCenter defaultCenter] postNotificationName:kLBStateChangedNotification object:nil];
    [self updateFloatingButtonAppearance];
}

- (void)updateFloatingButtonAppearance {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self updateFloatingButtonAppearance]; });
        return;
    }
    CodaLBFloatingButton *btn = self.overlayWindow.button;
    if (!btn) return;
    if ([self token].length == 0) {
        btn.statusColor = [UIColor colorWithWhite:0.55 alpha:1.0];
    } else if (self.lastError.length > 0) {
        btn.statusColor = [UIColor systemRedColor];
    } else {
        btn.statusColor = [UIColor colorWithRed:0.949 green:0.302 blue:0.620 alpha:1.0];
    }
    btn.alpha = [self token].length == 0 ? 0.82 : 1.0;
    [btn setNeedsDisplay];
}

- (void)updateFloatingButtonVisibility {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self updateFloatingButtonVisibility]; });
        return;
    }
    CodaLBOverlayWindow *win = self.overlayWindow;
    if (!win) return;
    BOOL showButton = [self showFloatingButton];
    if (win.button) win.button.hidden = !showButton;
    win.hidden = (!showButton || _settingsOpen);
}

#pragma mark Lifecycle

- (void)start {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [[CodaLBManager shared] start]; });
        return;
    }
    if (_started) return;
    _started = YES;
    [self appendLog:[NSString stringWithFormat:@"CodaListenBrainz 已加载 v%@", kLBVersion] isError:NO];
    [self ensureOverlay];
    [self updateFloatingButtonAppearance];
    [_timer invalidate];
    _timer = [NSTimer timerWithTimeInterval:1.0 target:self selector:@selector(tick) userInfo:nil repeats:YES];
    _timer.tolerance = 0.15;
    [[NSRunLoop mainRunLoop] addTimer:_timer forMode:NSRunLoopCommonModes];
    [self tick];
    [self flushPendingQueue];
}

- (void)appDidBecomeActive:(NSNotification *)note {
    [self appendLog:@"App 回到前台，刷新上报状态" isError:NO];
    [self ensureOverlay];
    [self tick];
    [self flushPendingQueue];
}

- (void)appDidEnterBackground:(NSNotification *)note {
    [self appendLog:@"App 进入后台，继续监听播放" isError:NO];
    NSDictionary *info = [MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo;
    [self observeInfo:info];
}

- (NSString *)appStateLabel {
    UIApplicationState state = [UIApplication sharedApplication].applicationState;
    if (state == UIApplicationStateBackground) return @"后台";
    if (state == UIApplicationStateInactive) return @"切换中";
    return @"前台";
}

- (void)tick {
    if (!self.overlayWindow) [self ensureOverlay];
    [self updateFloatingButtonVisibility];
    [self clampFloatingPillIfNeeded];
    if ([UIApplication sharedApplication].applicationState != UIApplicationStateBackground) {
        [self ensureThreeFingerGesture];
        [self checkSettingsDismissed];
    }
    NSDictionary *info = [MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo;
    [self observeInfo:info];
    double now = LBNow();
    if (_pendingQueue.count > 0 && !_flushingPending && now - _lastFlushAttempt > 60.0) {
        [self flushPendingQueue];
    }
}

#pragma mark Overlay

- (UIWindowScene *)activeWindowScene {
    UIWindowScene *fallback = nil;
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *ws = (UIWindowScene *)scene;
        if (ws.activationState == UISceneActivationStateForegroundActive) return ws;
        if (ws.activationState == UISceneActivationStateForegroundInactive && !fallback) fallback = ws;
    }
    return fallback;
}

- (void)ensureOverlay {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self ensureOverlay]; });
        return;
    }
    if (self.overlayWindow) return;
    UIWindowScene *scene = [self activeWindowScene];
    if (!scene) return;

    CGRect bounds = scene.coordinateSpace.bounds;
    CodaLBOverlayWindow *win = [[CodaLBOverlayWindow alloc] initWithWindowScene:scene];
    win.frame = bounds;
    win.windowLevel = UIWindowLevelAlert + 50.0;
    win.backgroundColor = [UIColor clearColor];
    UIViewController *root = [[UIViewController alloc] init];
    root.view.backgroundColor = [UIColor clearColor];
    win.rootViewController = root;
    root.view.frame = win.bounds;
    root.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

    CodaLBFloatingButton *btn = [[CodaLBFloatingButton alloc] initWithFrame:CGRectMake(0, 0, 46, 46)];
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    CGPoint center;
    if ([d objectForKey:kLBPillCenterXKey] && [d objectForKey:kLBPillCenterYKey]) {
        center = CGPointMake([d doubleForKey:kLBPillCenterXKey], [d doubleForKey:kLBPillCenterYKey]);
    } else {
        center = CGPointMake(bounds.size.width - 31.0, bounds.size.height * 0.38);
    }
    center = [self clampedPillCenter:center inBounds:bounds];
    btn.center = center;
    __weak typeof(self) weakSelf = self;
    btn.onTap = ^{
        [[CodaLBManager shared] openSettings];
    };
    btn.onMoved = ^(CGPoint c) {
        [weakSelf floatingButtonMovedToCenter:c];
    };
    [root.view addSubview:btn];
    win.button = btn;
    win.hidden = YES;
    self.overlayWindow = win;
    [self updateFloatingButtonAppearance];
    [self updateFloatingButtonVisibility];
}

- (CGPoint)clampedPillCenter:(CGPoint)c inBounds:(CGRect)b {
    CGFloat margin = 8.0;
    CGFloat half = 23.0;
    c.x = MAX(margin + half, MIN(b.size.width - margin - half, c.x));
    c.y = MAX(margin + half + 24.0, MIN(b.size.height - margin - half - 20.0, c.y));
    return c;
}

- (void)clampFloatingPillIfNeeded {
    if (!self.overlayWindow || !self.overlayWindow.button) return;
    UIWindowScene *scene = [self activeWindowScene];
    if (scene) {
        CGRect sceneBounds = scene.coordinateSpace.bounds;
        if (!CGRectEqualToRect(self.overlayWindow.frame, sceneBounds)) {
            self.overlayWindow.frame = sceneBounds;
        }
    }
    CGRect b = self.overlayWindow.bounds;
    CGPoint c = self.overlayWindow.button.center;
    CGPoint clamped = [self clampedPillCenter:c inBounds:b];
    if (fabs(clamped.x - c.x) > 0.5 || fabs(clamped.y - c.y) > 0.5) {
        self.overlayWindow.button.center = clamped;
    }
}

- (void)floatingButtonMovedToCenter:(CGPoint)center {
    if (!self.overlayWindow) return;
    CGRect b = self.overlayWindow.bounds;
    CGPoint clamped = [self clampedPillCenter:center inBounds:b];
    // Snap to nearest horizontal edge for a tidy resting spot.
    CGFloat margin = 8.0 + 23.0;
    CGFloat mid = b.size.width / 2.0;
    clamped.x = (clamped.x < mid) ? margin : (b.size.width - margin);
    [UIView animateWithDuration:0.2 animations:^{
        self.overlayWindow.button.center = clamped;
    }];
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    [d setDouble:clamped.x forKey:kLBPillCenterXKey];
    [d setDouble:clamped.y forKey:kLBPillCenterYKey];
}

- (UIViewController *)topPresentingViewController {
    UIWindow *key = nil;
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)scene).windows) {
            if (w == self.overlayWindow) continue;
            if (w.isKeyWindow) { key = w; break; }
        }
        if (key) break;
    }
    if (!key) {
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                if (w == self.overlayWindow) continue;
                if (!w.hidden && w.windowLevel <= UIWindowLevelNormal) { key = w; break; }
            }
            if (key) break;
        }
    }
    UIViewController *vc = key.rootViewController;
    while (vc.presentedViewController && !vc.presentedViewController.isBeingDismissed) {
        vc = vc.presentedViewController;
    }
    return vc;
}

- (void)openSettings {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self openSettings]; });
        return;
    }
    if (_settingsOpen) {
        if (self.settingsNav.presentingViewController != nil) return;
        _settingsOpen = NO;
        self.settingsNav = nil;
    }
    UIViewController *top = [self topPresentingViewController];
    if (!top) {
        [self appendLog:@"找不到可用于展示设置页的界面" isError:YES];
        return;
    }
    _settingsOpen = YES;
    [self updateFloatingButtonVisibility];
    UIViewController *host = [CodaLBSettingsHost makeController];
    host.modalPresentationStyle = UIModalPresentationFormSheet;
    self.settingsNav = host;
    [top presentViewController:host animated:YES completion:nil];
}

- (void)settingsDidClose {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self settingsDidClose]; });
        return;
    }
    _settingsOpen = NO;
    self.settingsNav = nil;
    [self updateFloatingButtonVisibility];
    [self updateFloatingButtonAppearance];
}

- (void)settingsClosedNotification:(NSNotification *)note {
    [self settingsDidClose];
}

- (void)checkSettingsDismissed {
    if (!_settingsOpen) return;
    UIViewController *host = self.settingsNav;
    if (!host) {
        // Still inside the presentation turn; only clear when the flag is
        // left dangling without a host for a full tick.
        return;
    }
    if (host.isBeingPresented || host.isBeingDismissed) return;
    if (host.presentingViewController == nil) {
        [self settingsDidClose];
    }
}

#pragma mark - Three-finger long press entry

static char kLBThreeFingerGestureKey;

- (void)ensureThreeFingerGesture {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self ensureThreeFingerGesture]; });
        return;
    }
    for (UIWindow *window in [UIApplication sharedApplication].windows) {
        if (window == self.overlayWindow) continue;
        if (window.hidden || window.alpha <= 0.01) continue;
        BOOL found = NO;
        for (UIGestureRecognizer *g in window.gestureRecognizers) {
            if (objc_getAssociatedObject(g, &kLBThreeFingerGestureKey)) { found = YES; break; }
        }
        if (found) continue;
        UILongPressGestureRecognizer *g = [[UILongPressGestureRecognizer alloc] initWithTarget:self
                                                                                        action:@selector(handleThreeFingerLongPress:)];
        g.numberOfTouchesRequired = 3;
        g.minimumPressDuration = 0.8;
        g.allowableMovement = 35.0;
        g.cancelsTouchesInView = NO;
        g.delaysTouchesBegan = NO;
        g.delaysTouchesEnded = NO;
        g.delegate = self;
        objc_setAssociatedObject(g, &kLBThreeFingerGestureKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [window addGestureRecognizer:g];
    }
}

- (void)handleThreeFingerLongPress:(UILongPressGestureRecognizer *)recognizer {
    if (recognizer.state != UIGestureRecognizerStateBegan) return;
    UIImpactFeedbackGenerator *feedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
    [feedback impactOccurred];
    [self appendLog:@"三指长按：打开 ListenBrainz 设置" isError:NO];
    [self openSettings];
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    return YES;
}

#pragma mark - Coda Settings entry

static const NSInteger kLBSettingsEntryButtonTag = 9202;

- (UIViewController *)findSettingsViewController {
    for (UIWindow *window in [UIApplication sharedApplication].windows) {
        if (window == self.overlayWindow) continue;
        if (!window.rootViewController) continue;
        UIViewController *found = [self findSettingsViewControllerIn:window.rootViewController depth:0];
        if (found) return found;
    }
    return nil;
}

- (UIViewController *)findSettingsViewControllerIn:(UIViewController *)vc depth:(NSInteger)depth {
    if (!vc || depth > 12) return nil;
    if ([self isSettingsPageViewController:vc]) return vc;
    if (vc.presentedViewController) {
        UIViewController *found = [self findSettingsViewControllerIn:vc.presentedViewController depth:depth + 1];
        if (found) return found;
    }
    for (UIViewController *child in vc.childViewControllers) {
        UIViewController *found = [self findSettingsViewControllerIn:child depth:depth + 1];
        if (found) return found;
    }
    return nil;
}

- (void)collectSettingsMatchesInView:(UIView *)view remaining:(NSUInteger *)remaining found:(NSMutableSet<NSString *> *)found {
    if (!view || *remaining == 0 || found.count >= 2) return;
    (*remaining)--;
    static NSArray<NSString *> *keywords = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        keywords = @[@"通用", @"自定义源管理", @"存储空间", @"运行日志", @"关于",
                     @"音乐账号", @"退出登录", @"清除缓存", @"同步设置", @"自动混音"];
    });
    NSMutableArray<NSString *> *texts = [NSMutableArray array];
    if ([view isKindOfClass:[UILabel class]]) {
        NSString *t = ((UILabel *)view).text;
        if (t.length > 0) [texts addObject:t];
    }
    if ([view isKindOfClass:[UIButton class]]) {
        NSString *t = [((UIButton *)view) titleForState:UIControlStateNormal];
        if (t.length > 0) [texts addObject:t];
    }
    NSString *ax = view.accessibilityLabel;
    if (ax.length > 0 && ![texts containsObject:ax]) [texts addObject:ax];
    for (NSString *t in texts) {
        for (NSString *kw in keywords) {
            if ([t containsString:kw]) [found addObject:kw];
        }
    }
    if (found.count >= 2) return;
    for (UIView *sub in view.subviews) {
        [self collectSettingsMatchesInView:sub remaining:remaining found:found];
        if (*remaining == 0 || found.count >= 2) return;
    }
}

- (BOOL)isSettingsPageViewController:(UIViewController *)vc {
    if (!vc || [vc isKindOfClass:[CodaLBSettingsViewController class]]) return NO;
    if ([vc isKindOfClass:[UINavigationController class]] ||
        [vc isKindOfClass:[UITabBarController class]] ||
        [vc isKindOfClass:[UISplitViewController class]]) {
        return NO;
    }
    UIView *view = vc.view;
    if (!view || !view.window) return NO;
    UINavigationController *nav = vc.navigationController;
    if (nav && nav.topViewController != vc) return NO;
    if (nav && nav.viewControllers.count > 1) return NO;

    NSArray<NSString *> *titles = @[vc.navigationItem.title ?: @"", vc.title ?: @"", nav.navigationBar.topItem.title ?: @""];
    for (NSString *t in titles) {
        if ([t containsString:@"设置"] || [[t lowercaseString] containsString:@"settings"]) return YES;
    }

    NSUInteger remaining = 5000;
    NSMutableSet<NSString *> *found = [NSMutableSet set];
    [self collectSettingsMatchesInView:view remaining:&remaining found:found];
    return found.count >= 2;
}

- (UINavigationBar *)findVisibleSettingsNavBar {
    for (UIWindow *window in [UIApplication sharedApplication].windows) {
        if (window == self.overlayWindow) continue;
        UINavigationBar *bar = [self findSettingsNavBarInView:window depth:0];
        if (bar) return bar;
    }
    return nil;
}

- (UINavigationBar *)findSettingsNavBarInView:(UIView *)view depth:(NSInteger)depth {
    if (!view || depth > 12) return nil;
    if ([view isKindOfClass:[UINavigationBar class]]) {
        UINavigationBar *bar = (UINavigationBar *)view;
        if (!bar.hidden && bar.window && !bar.backItem) {
            NSString *title = bar.topItem.title ?: @"";
            if ([title containsString:@"设置"] || [[title lowercaseString] containsString:@"settings"]) return bar;
        }
    }
    for (UIView *sub in view.subviews) {
        UINavigationBar *bar = [self findSettingsNavBarInView:sub depth:depth + 1];
        if (bar) return bar;
    }
    return nil;
}

- (void)addFallbackSettingsEntryToNavBar:(UINavigationBar *)bar {
    for (UIView *sub in bar.subviews) {
        if (sub.tag == kLBSettingsEntryButtonTag) {
            sub.hidden = NO;
            _fallbackEntryAdded = YES;
            return;
        }
    }
    UIButton *entry = [UIButton buttonWithType:UIButtonTypeSystem];
    entry.tag = kLBSettingsEntryButtonTag;
    [entry setTitle:@"ListenBrainz" forState:UIControlStateNormal];
    entry.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightMedium];
    [entry sizeToFit];
    CGFloat width = MAX(104.0, entry.bounds.size.width + 6.0);
    entry.frame = CGRectMake(12.0, 0.0, width, 44.0);
    entry.autoresizingMask = UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;
    [entry addTarget:self action:@selector(settingsEntryTapped:) forControlEvents:UIControlEventTouchUpInside];
    [bar addSubview:entry];
    _fallbackEntryAdded = YES;
}

- (void)removeTaggedView:(NSInteger)tag inView:(UIView *)view {
    if (!view) return;
    for (UIView *sub in [view.subviews copy]) {
        if (sub.tag == tag) {
            [sub removeFromSuperview];
        } else {
            [self removeTaggedView:tag inView:sub];
        }
    }
}

- (void)removeFallbackSettingsEntryButtons {
    if (!_fallbackEntryAdded) return;
    _fallbackEntryAdded = NO;
    for (UIWindow *window in [UIApplication sharedApplication].windows) {
        [self removeTaggedView:kLBSettingsEntryButtonTag inView:window];
    }
}

- (void)refreshSettingsEntry {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self refreshSettingsEntry]; });
        return;
    }
    UIViewController *settingsVC = [self findSettingsViewController];
    if (settingsVC) {
        UINavigationItem *navItem = settingsVC.navigationItem;
        BOOL hasButton = NO;
        for (UIBarButtonItem *item in navItem.leftBarButtonItems) {
            if ([item.title isEqualToString:@"ListenBrainz"]) { hasButton = YES; break; }
        }
        if (!hasButton) {
            UIBarButtonItem *entry = [[UIBarButtonItem alloc] initWithTitle:@"ListenBrainz"
                                                                      style:UIBarButtonItemStylePlain
                                                                     target:self
                                                                     action:@selector(settingsEntryTapped:)];
            NSMutableArray<UIBarButtonItem *> *left = [navItem.leftBarButtonItems mutableCopy] ?: [NSMutableArray array];
            [left addObject:entry];
            navItem.leftBarButtonItems = left;
        }
        if (_fallbackEntryAdded) [self removeFallbackSettingsEntryButtons];
        return;
    }

    UINavigationBar *bar = [self findVisibleSettingsNavBar];
    if (!bar) {
        if (_fallbackEntryAdded) [self removeFallbackSettingsEntryButtons];
        return;
    }
    [self addFallbackSettingsEntryToNavBar:bar];
}

- (void)settingsEntryTapped:(id)sender {
    [self openSettings];
}

#pragma mark Playback monitoring

- (void)creditCurrentTrackUpToNow {
    CodaLBTrackState *cur = self.currentTrack;
    if (!cur || !cur.confirmed || cur.lastRate <= 0.05) return;
    double now = LBNow();
    double dt = now - cur.lastObservedAt;
    if (dt <= 0.0) {
        cur.lastObservedAt = now;
        return;
    }
    // In the background Coda may only push a new NowPlaying snapshot at track
    // changes (or the timer may be throttled). Audio kept playing, so credit
    // wall-clock time; cap it at the track length to guard against a suspended
    // app coming back with a stale playback rate.
    double cap = cur.duration > 1.0 ? cur.duration + 5.0 : 600.0;
    if (dt > cap) dt = cap;
    cur.listenedSeconds += dt;
    cur.lastObservedAt = now;
    [self maybeSubmitCurrentTrack];
}

- (void)observeInfo:(NSDictionary *)info {
    if (![NSThread isMainThread]) {
        NSDictionary *copy = [info isKindOfClass:[NSDictionary class]] ? [info copy] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{ [self observeInfo:copy]; });
        return;
    }
    if (![info isKindOfClass:[NSDictionary class]]) {
        if (self.currentTrack) {
            [self creditCurrentTrackUpToNow];
            [self finishCurrentTrackWithReason:@"播放信息清空"];
        }
        return;
    }

    NSString *rawTitle = LBString(info[MPMediaItemPropertyTitle]);
    NSString *artist = LBString(info[MPMediaItemPropertyArtist]);
    NSString *album = LBString(info[MPMediaItemPropertyAlbumTitle]);
    double duration = LBDouble(info[MPMediaItemPropertyPlaybackDuration]);
    double elapsed = LBDouble(info[MPNowPlayingInfoPropertyElapsedPlaybackTime]);
    double rate = LBDouble(info[MPNowPlayingInfoPropertyPlaybackRate]);

    if (rawTitle.length == 0) {
        if (self.currentTrack) {
            [self creditCurrentTrackUpToNow];
            [self finishCurrentTrackWithReason:@"播放信息清空"];
        }
        return;
    }

    double now = LBNow();
    CodaLBTrackState *cur = self.currentTrack;
    if (cur) [self creditCurrentTrackUpToNow];
    BOOL isNew = NO;
    if (!cur) {
        isNew = YES;
    } else {
        BOOL artistChanged = ![artist isEqualToString:cur.artist];
        BOOL albumChanged = ![album isEqualToString:cur.album];
        BOOL titleChanged = ![rawTitle isEqualToString:cur.lastRawTitle];

        // Duration refinements (stream metadata often settles a few seconds
        // after the first snapshot) must NOT create a fake new track.
        if (artistChanged || albumChanged) {
            isNew = YES;
        }
        if (!isNew && titleChanged) {
            if (cur.lastRawTitle.length == 0) {
                isNew = YES;
            } else if (elapsed < 2.0 && cur.lastElapsed > 2.0) {
                // New metadata at elapsed ~0 after the previous track had
                // progressed: a real track change, even if artist/album/duration
                // happen to be identical.
                isNew = YES;
            } else {
                // Same artist/album/duration, title changed while playback is
                // already progressing: treat as lyric/display-line overwrite.
                // Keep cur.title as the real song title.
                if (!cur.lastLoggedLyricTitle.length) {
                    [self appendLog:[NSString stringWithFormat:@"标题被显示行改写，保留真歌名「%@」（当前行：%@）", cur.title, rawTitle] isError:NO];
                }
                cur.lastLoggedLyricTitle = rawTitle;
            }
        }
        if (!isNew && !titleChanged && rate > 0.05 && elapsed < 2.0 &&
            cur.lastElapsed > 10.0 && cur.confirmed) {
            // Same song restarted (repeat-one or manual replay).
            isNew = YES;
        }
    }

    if (isNew) {
        if (cur) [self finishCurrentTrackWithReason:@"切换曲目"];
        cur = [[CodaLBTrackState alloc] init];
        cur.title = rawTitle;
        cur.artist = artist;
        cur.album = album;
        cur.lastRawTitle = rawTitle;
        cur.duration = duration;
        cur.lastElapsed = elapsed;
        cur.lastObservedAt = now;
        cur.lastProgressAt = now;
        cur.lastRate = rate;
        cur.startedAt = now;
        self.currentTrack = cur;
        [self appendLog:[NSString stringWithFormat:@"检测到曲目: %@ - %@ | 时长 %.0fs | %@ rate %.2f 进度 %.1fs",
                         cur.title, cur.artist, cur.duration, [self appStateLabel], rate, elapsed] isError:NO];
    } else {
        if (duration > 1.0 && fabs(duration - cur.duration) > 0.2) {
            double oldDuration = cur.duration;
            cur.duration = duration;
            if (oldDuration <= 1.0 || fabs(duration - oldDuration) > 1.5) {
                [self appendLog:[NSString stringWithFormat:@"更新曲目时长: %.0fs → %.0fs", oldDuration, duration] isError:NO];
            }
        }
        if (cur.lastRawTitle.length == 0) cur.lastRawTitle = rawTitle;
    }

    BOOL ratePlaying = rate > 0.05;
    UIApplicationState appState = [UIApplication sharedApplication].applicationState;
    BOOL inBackground = (appState == UIApplicationStateBackground);

    if (!cur.confirmed) {
        BOOL elapsedAdvanced = ratePlaying && elapsed > cur.lastElapsed + 0.03;
        // In the background Coda can update the title/rate while leaving
        // elapsed frozen at 0 until the UI returns. A nonzero rate in the
        // background is enough to know audio is actually playing.
        BOOL backgroundPlaying = ratePlaying &&
            (inBackground || (gHasSeenPlayback && appState != UIApplicationStateActive));
        if (elapsedAdvanced || backgroundPlaying) {
            cur.confirmed = YES;
            gHasSeenPlayback = YES;
            cur.startedAt = now - MAX(0.0, elapsed);
            cur.lastProgressAt = now;
            cur.lastObservedAt = now;
            cur.lastElapsed = elapsed;
            cur.lastRate = rate;
            cur.listenedSeconds = 0;
            NSString *source = (backgroundPlaying && !elapsedAdvanced) ? @"后台判定" : @"进度推进";
            [self appendLog:[NSString stringWithFormat:@"▶ 开始播放（%@）: %@ - %@ | 时长 %.0fs | 进度 %.1fs",
                             source, cur.title, cur.artist, cur.duration, elapsed] isError:NO];
            [self sendPlayingNowIfNeededForTrack:cur];
            [self postStateChange];
        } else {
            // Waiting for real playback evidence (guards against stale
            // NowPlaying info left over from a previous session on cold start).
            cur.lastElapsed = elapsed;
            cur.lastObservedAt = now;
            cur.lastRate = rate;
        }
        return;
    }

    // The interval since the last observation was already credited above
    // while the previous rate was playing; just refresh the snapshot.
    cur.lastObservedAt = now;
    cur.lastElapsed = elapsed;
    cur.lastRate = rate;
    [self maybeSubmitCurrentTrack];
}

- (void)finishCurrentTrackWithReason:(NSString *)reason {
    CodaLBTrackState *cur = self.currentTrack;
    if (!cur) return;
    [self creditCurrentTrackUpToNow];
    [self maybeSubmitCurrentTrack];
    if (cur.confirmed) {
        [self appendLog:[NSString stringWithFormat:@"结束播放（%@）: %@ - %@ | 已听 %.0fs | 已上报:%@",
                         reason, cur.title, cur.artist, cur.listenedSeconds,
                         cur.submitted ? @"是" : @"否"] isError:NO];
    }
    self.currentTrack = nil;
    [self postStateChange];
}

- (double)thresholdSecondsForTrack:(CodaLBTrackState *)track {
    double duration = track.duration;
    double threshold = duration > 0.5 ? MIN(duration * [self thresholdPercent] / 100.0, 240.0) : 240.0;
    return MAX(1.0, threshold);
}

- (void)sendPlayingNowIfNeededForTrack:(CodaLBTrackState *)track {
    if (!track || !track.confirmed || track.playingNowSent) return;
    if (![self isEnabled] || ![self playingNowEnabled]) return;
    if ([self token].length == 0) {
        if (!track.missingTokenLogged) {
            track.missingTokenLogged = YES;
            [self appendLog:@"尚未配置 ListenBrainz Token，跳过上报（点 LB 悬浮球配置）" isError:YES];
            self.lastError = @"未配置 Token";
            [self updateFloatingButtonAppearance];
            [self postStateChange];
        }
        return;
    }
    track.playingNowSent = YES;
    NSDictionary *item = [self itemForTrack:track playedNow:YES listenedAt:0];
    NSString *label = [NSString stringWithFormat:@"%@ - %@", track.title, track.artist];
    __weak typeof(self) weakSelf = self;
    [self submitListenType:@"playing_now" item:item label:label isSingle:NO enqueueOnFailure:NO completion:^(BOOL ok, NSString *detail) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        if (ok) self.lastError = nil;
        [self postStateChange];
    }];
}

- (void)maybeSubmitCurrentTrack {
    CodaLBTrackState *cur = self.currentTrack;
    if (!cur || !cur.confirmed || cur.submitted) return;
    if (![self isEnabled]) return;
    if ([self token].length == 0) {
        if (!cur.missingTokenLogged) {
            cur.missingTokenLogged = YES;
            [self appendLog:@"尚未配置 ListenBrainz Token，跳过上报（点 LB 悬浮球配置）" isError:YES];
            self.lastError = @"未配置 Token";
            [self updateFloatingButtonAppearance];
        }
        return;
    }
    double threshold = [self thresholdSecondsForTrack:cur];
    if (cur.listenedSeconds + 0.25 < threshold) return;
    cur.submitted = YES;
    cur.listenedAt = (NSInteger)floor(cur.startedAt);
    NSString *label = [NSString stringWithFormat:@"%@ - %@", cur.title, cur.artist];
    [self appendLog:[NSString stringWithFormat:@"达到上报门槛（已听 %.0fs / 门槛 %.0fs），提交 single: %@",
                     cur.listenedSeconds, threshold, label] isError:NO];
    NSDictionary *item = [self itemForTrack:cur playedNow:NO listenedAt:cur.listenedAt];
    __weak typeof(self) weakSelf = self;
    [self submitListenType:@"single" item:item label:label isSingle:YES enqueueOnFailure:YES completion:^(BOOL ok, NSString *detail) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        if (ok) self.lastError = nil;
        [self postStateChange];
    }];
}

- (NSDictionary *)itemForTrack:(CodaLBTrackState *)track playedNow:(BOOL)playedNow listenedAt:(NSInteger)listenedAt {
    NSMutableDictionary *additional = [@{
        @"media_player": @"Coda",
        @"music_service": @"coda",
        @"submission_client": kLBClientName,
        @"submission_client_version": kLBVersion,
    } mutableCopy];
    if (track.duration > 0.0) {
        additional[@"duration"] = @((NSInteger)llround(track.duration));
    }
    NSMutableDictionary *metadata = [@{
        @"artist_name": track.artist.length ? track.artist : @"Unknown artist",
        @"track_name": track.title.length ? track.title : @"Unknown track",
        @"additional_info": [additional copy],
    } mutableCopy];
    if (track.album.length > 0) metadata[@"release_name"] = track.album;
    if (playedNow) {
        return @{@"track_metadata": [metadata copy]};
    }
    return @{@"listened_at": @(listenedAt), @"track_metadata": [metadata copy]};
}

#pragma mark ListenBrainz API

- (void)validateAndSaveToken:(NSString *)rawToken completion:(void (^)(BOOL ok, NSString *message))completion {
    NSString *token = [rawToken stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (token.length == 0) {
        if (completion) completion(NO, @"请输入 ListenBrainz User Token。");
        return;
    }
    NSURL *url = [NSURL URLWithString:[kLBAPIBase stringByAppendingString:@"/1/validate-token"]];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = @"GET";
    req.timeoutInterval = 15.0;
    [req setValue:[@"Token " stringByAppendingString:token] forHTTPHeaderField:@"Authorization"];
    [req setValue:@"application/json" forHTTPHeaderField:@"Accept"];

    __weak typeof(self) weakSelf = self;
    NSURLSessionDataTask *task = [_session dataTaskWithRequest:req
                                            completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger status = [response isKindOfClass:[NSHTTPURLResponse class]]
            ? [(NSHTTPURLResponse *)response statusCode] : 0;
        NSString *text = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"";
        id json = nil;
        if (data) {
            json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        }
        NSDictionary *jsonDict = [json isKindOfClass:[NSDictionary class]] ? (NSDictionary *)json : nil;
        BOOL ok = !error && status >= 200 && status < 300 &&
                  [jsonDict[@"valid"] boolValue];
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) return;
            if (ok) {
                NSString *userName = LBString(jsonDict[@"user_name"]);
                if (!userName.length) userName = @"ListenBrainz";
                NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
                [d setObject:token forKey:kLBTokenKey];
                [d setObject:userName forKey:kLBUserNameKey];
                self.lastError = nil;
                [self appendLog:[NSString stringWithFormat:@"Token 校验成功，已登录: %@", userName] isError:NO];
                [self updateFloatingButtonAppearance];
                [self postStateChange];
                [self flushPendingQueue];
                if (self.currentTrack && self.currentTrack.confirmed) {
                    [self sendPlayingNowIfNeededForTrack:self.currentTrack];
                    [self maybeSubmitCurrentTrack];
                }
                if (completion) completion(YES, [NSString stringWithFormat:@"已登录 ListenBrainz：%@", userName]);
            } else {
                NSString *detail;
                if (error) {
                    detail = error.localizedDescription;
                } else if (status == 401) {
                    detail = @"Token 无效（HTTP 401）";
                } else {
                    NSString *trimmed = text.length > 160 ? [text substringToIndex:160] : text;
                    detail = [NSString stringWithFormat:@"HTTP %ld %@", (long)status, trimmed ?: @""];
                }
                self.lastError = detail;
                [self appendLog:[NSString stringWithFormat:@"Token 校验失败: %@", detail] isError:YES];
                [self updateFloatingButtonAppearance];
                [self postStateChange];
                if (completion) completion(NO, detail);
            }
        });
    }];
    [task resume];
}

- (void)submitListenType:(NSString *)type
                    item:(NSDictionary *)item
                   label:(NSString *)label
                isSingle:(BOOL)isSingle
       enqueueOnFailure:(BOOL)enqueueOnFailure
              completion:(void (^)(BOOL ok, NSString *detail))completion {
    NSString *token = [self token];
    if (token.length == 0) {
        if (completion) completion(NO, @"缺少 Token");
        return;
    }
    NSDictionary *body = @{@"listen_type": type, @"payload": @[item]};
    NSError *jsonErr = nil;
    NSData *json = [NSJSONSerialization dataWithJSONObject:body options:0 error:&jsonErr];
    if (!json) {
        NSString *detail = jsonErr.localizedDescription ?: @"JSON 编码失败";
        [self appendLog:[NSString stringWithFormat:@"构造 %@ 请求失败: %@", type, detail] isError:YES];
        if (completion) completion(NO, detail);
        return;
    }
    NSURL *url = [NSURL URLWithString:[kLBAPIBase stringByAppendingString:@"/1/submit-listens"]];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = @"POST";
    req.timeoutInterval = 15.0;
    [req setValue:[@"Token " stringByAppendingString:token] forHTTPHeaderField:@"Authorization"];
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [req setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    req.HTTPBody = json;

    __weak typeof(self) weakSelf = self;
    NSURLSessionDataTask *task = [_session dataTaskWithRequest:req
                                            completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger status = [response isKindOfClass:[NSHTTPURLResponse class]]
            ? [(NSHTTPURLResponse *)response statusCode] : 0;
        NSString *text = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"";
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) return;
            BOOL ok = !error && status >= 200 && status < 300;
            if (ok) {
                [self appendLog:[NSString stringWithFormat:@"%@ 成功 (HTTP %ld): %@", type, (long)status, label] isError:NO];
                self.lastError = nil;
                if (completion) completion(YES, nil);
            } else {
                NSString *detail;
                if (error) {
                    detail = error.localizedDescription ?: @"网络错误";
                } else {
                    NSString *trimmed = text.length > 180 ? [text substringToIndex:180] : text;
                    detail = [NSString stringWithFormat:@"HTTP %ld %@", (long)status, trimmed ?: @""];
                }
                [self appendLog:[NSString stringWithFormat:@"%@ 失败: %@ | %@", type, label, detail] isError:YES];
                self.lastError = detail;
                if (enqueueOnFailure && isSingle) {
                    [self enqueuePendingItem:item label:label];
                }
                if (completion) completion(NO, detail);
            }
            [self postStateChange];
        });
    }];
    [task resume];
}

- (void)enqueuePendingItem:(NSDictionary *)item label:(NSString *)label {
    if (!item) return;
    if (_pendingQueue.count >= kLBMaxPending) {
        [_pendingQueue removeObjectAtIndex:0];
    }
    [_pendingQueue addObject:item];
    [[NSUserDefaults standardUserDefaults] setObject:[_pendingQueue copy] forKey:kLBPendingKey];
    [self appendLog:[NSString stringWithFormat:@"已加入待重试队列（%lu 条）: %@", (unsigned long)_pendingQueue.count, label] isError:NO];
}

- (NSString *)labelForPendingItem:(NSDictionary *)item {
    NSDictionary *md = [item[@"track_metadata"] isKindOfClass:[NSDictionary class]] ? item[@"track_metadata"] : nil;
    NSString *title = LBString(md[@"track_name"]);
    NSString *artist = LBString(md[@"artist_name"]);
    if (!title.length) return @"待重试记录";
    return [NSString stringWithFormat:@"%@ - %@", title, artist];
}

- (void)flushPendingQueue {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self flushPendingQueue]; });
        return;
    }
    if (_flushingPending || _pendingQueue.count == 0) return;
    if ([self token].length == 0) return;
    NSDictionary *item = _pendingQueue.firstObject;
    NSString *label = [self labelForPendingItem:item];
    _flushingPending = YES;
    _lastFlushAttempt = LBNow();
    __weak typeof(self) weakSelf = self;
    [self submitListenType:@"single"
                       item:item
                      label:label
                   isSingle:NO
          enqueueOnFailure:NO
                 completion:^(BOOL ok, NSString *detail) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        self->_flushingPending = NO;
        if (ok && self->_pendingQueue.count > 0) {
            [self->_pendingQueue removeObjectAtIndex:0];
            [[NSUserDefaults standardUserDefaults] setObject:[self->_pendingQueue copy] forKey:kLBPendingKey];
            [self appendLog:[NSString stringWithFormat:@"待重试队列剩余 %lu 条", (unsigned long)self->_pendingQueue.count] isError:NO];
            dispatch_async(dispatch_get_main_queue(), ^{ [self flushPendingQueue]; });
        } else {
            self->_lastFlushAttempt = LBNow();
        }
    }];
}

#pragma mark Status

- (NSString *)statusText {
    if (![NSThread isMainThread]) {
        __block NSString *text = nil;
        dispatch_sync(dispatch_get_main_queue(), ^{
            text = [[CodaLBManager shared] statusText];
        });
        return text ?: @"";
    }
    NSMutableString *s = [NSMutableString string];
    NSString *token = [self token];
    if (token.length == 0) {
        [s appendString:@"账号：未配置 Token\n"];
    } else if ([self userName].length > 0) {
        [s appendFormat:@"账号：%@\n", [self userName]];
    } else {
        [s appendString:@"账号：已保存 Token\n"];
    }
    if (![self isEnabled]) {
        [s appendString:@"自动上报：已关闭"];
    } else {
        CodaLBTrackState *cur = self.currentTrack;
        if (!cur) {
            [s appendString:@"播放：暂未检测到播放"];
        } else if (!cur.confirmed) {
            [s appendFormat:@"播放：检测到「%@ - %@」，等待真实播放…", cur.title, cur.artist];
        } else {
            double threshold = [self thresholdSecondsForTrack:cur];
            [s appendFormat:@"正在播放：%@ - %@\n已听 %.0fs / 门槛 %.0fs%@",
             cur.title, cur.artist, cur.listenedSeconds, threshold,
             cur.submitted ? @"（已提交）" : @""];
            if (cur.listenedSeconds < threshold && !cur.submitted) {
                [s appendFormat:@"\n距离上报还差 %.0fs", MAX(0.0, threshold - cur.listenedSeconds)];
            }
        }
    }
    if (self.lastError.length > 0) {
        [s appendFormat:@"\n最近错误：%@", self.lastError];
    }
    return s;
}

@end

#pragma mark - Library "more" menu entry (dylib-only)

static NSString * const kCodaLBMenuEntryTitle = @"ListenBrainz 播放上报";
static NSString * const kCodaLBMenuEntryIdentifier = @"com.codalistenbrainz.library-menu-entry";

static void CodaLBOpenSettingsFromLibraryMenu(void) {
    NSLog(@"[CodaLB] library more-menu entry selected");
    [[CodaLBManager shared] noteMenuHookMessage:@"音乐库更多菜单：点击 ListenBrainz 入口"];
    // Let the system menu finish dismissing before presenting our sheet.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [[CodaLBManager shared] openSettings];
    });
}

static BOOL CodaLBIsKnownLibraryMenuTitle(NSString *title) {
    if (title.length == 0) return NO;
    static NSSet<NSString *> *titles;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        titles = [NSSet setWithArray:@[
            @"我的收藏", @"播放排行", @"网易云播客", @"听歌报告",
            @"我的最愛", @"播放排名", @"網易雲播客", @"聽歌報告",
            @"Collections", @"Play Ranking", @"NetEase Podcasts", @"Listening Report"
        ]];
    });
    return [titles containsObject:title];
}

static NSArray<UIMenuElement *> *CodaLBAugmentMenuChildren(NSArray<UIMenuElement *> *children) {
    if (![children isKindOfClass:[NSArray class]] || children.count == 0) return children;

    NSUInteger matches = 0;
    BOOL ownsEntry = NO;
    for (UIMenuElement *element in children) {
        NSString *title = [element respondsToSelector:@selector(title)] ? element.title : nil;
        if ([title isEqualToString:kCodaLBMenuEntryTitle]) ownsEntry = YES;
        if (CodaLBIsKnownLibraryMenuTitle(title)) matches++;
        if ([element isKindOfClass:[UIMenu class]]) {
            for (UIMenuElement *sub in ((UIMenu *)element).children) {
                NSString *subTitle = [sub respondsToSelector:@selector(title)] ? sub.title : nil;
                if ([subTitle isEqualToString:kCodaLBMenuEntryTitle]) ownsEntry = YES;
                if (CodaLBIsKnownLibraryMenuTitle(subTitle)) matches++;
            }
        }
    }
    if (ownsEntry || matches < 2) return children;

    UIImage *icon = [UIImage systemImageNamed:@"antenna.radiowaves.left.and.right"];
    UIAction *entry = [UIAction actionWithTitle:kCodaLBMenuEntryTitle
                                         image:icon
                                    identifier:kCodaLBMenuEntryIdentifier
                                       handler:^(__kindof UIAction *action) {
        CodaLBOpenSettingsFromLibraryMenu();
    }];
    NSMutableArray<UIMenuElement *> *updated = [children mutableCopy];
    [updated addObject:entry];
    NSLog(@"[CodaLB] library more-menu entry injected (%lu title matches)", (unsigned long)matches);
    static BOOL loggedInjection = NO;
    if (!loggedInjection) {
        loggedInjection = YES;
        [[CodaLBManager shared] noteMenuHookMessage:
            [NSString stringWithFormat:@"音乐库更多菜单：已注入 ListenBrainz 入口（匹配 %lu 项）", (unsigned long)matches]];
    }
    return [updated copy];
}

static UIMenu *CodaLBAugmentMenu(UIMenu *menu) {
    if (![menu isKindOfClass:[UIMenu class]]) return menu;
    NSArray<UIMenuElement *> *children = menu.children;
    NSArray<UIMenuElement *> *updated = CodaLBAugmentMenuChildren(children);
    if (updated == children) return menu;
    UIMenu *rebuilt = [UIMenu menuWithTitle:(menu.title ?: @"")
                                      image:menu.image
                                 identifier:menu.identifier
                                    options:menu.options
                                   children:updated];
    return rebuilt ?: menu;
}

@interface UIMenu (CodaListenBrainzMenuEntry)
+ (UIMenu *)lb_menuWithTitle:(NSString *)title
                       image:(nullable UIImage *)image
                  identifier:(nullable UIMenuIdentifier)identifier
                     options:(UIMenuOptions)options
                    children:(NSArray<UIMenuElement *> *)children;
+ (UIMenu *)lb_menuWithChildren:(NSArray<UIMenuElement *> *)children;
- (instancetype)lb_initWithTitle:(NSString *)title
                           image:(nullable UIImage *)image
                      identifier:(nullable UIMenuIdentifier)identifier
                         options:(UIMenuOptions)options
                        children:(NSArray<UIMenuElement *> *)children;
@end

@implementation UIMenu (CodaListenBrainzMenuEntry)

+ (UIMenu *)lb_menuWithTitle:(NSString *)title
                       image:(nullable UIImage *)image
                  identifier:(nullable UIMenuIdentifier)identifier
                     options:(UIMenuOptions)options
                    children:(NSArray<UIMenuElement *> *)children {
    NSArray<UIMenuElement *> *updated = CodaLBAugmentMenuChildren(children);
    return [self lb_menuWithTitle:title image:image identifier:identifier options:options children:updated];
}

+ (UIMenu *)lb_menuWithChildren:(NSArray<UIMenuElement *> *)children {
    NSArray<UIMenuElement *> *updated = CodaLBAugmentMenuChildren(children);
    return [self lb_menuWithChildren:updated];
}

- (instancetype)lb_initWithTitle:(NSString *)title
                           image:(nullable UIImage *)image
                      identifier:(nullable UIMenuIdentifier)identifier
                         options:(UIMenuOptions)options
                        children:(NSArray<UIMenuElement *> *)children {
    NSArray<UIMenuElement *> *updated = CodaLBAugmentMenuChildren(children);
    return [self lb_initWithTitle:title image:image identifier:identifier options:options children:updated];
}

@end

@interface UIContextMenuConfiguration (CodaListenBrainzMenuEntry)
+ (instancetype)lb_configurationWithIdentifier:(nullable id<NSCopying>)identifier
                               previewProvider:(nullable UIViewController *(^)(void))previewProvider
                                actionProvider:(nullable UIMenu *(^)(NSArray<UIMenuElement *> *))actionProvider;
@end

@implementation UIContextMenuConfiguration (CodaListenBrainzMenuEntry)

+ (instancetype)lb_configurationWithIdentifier:(nullable id<NSCopying>)identifier
                               previewProvider:(nullable UIViewController *(^)(void))previewProvider
                                actionProvider:(nullable UIMenu *(^)(NSArray<UIMenuElement *> *))actionProvider {
    if (!actionProvider) {
        return [self lb_configurationWithIdentifier:identifier
                                    previewProvider:previewProvider
                                     actionProvider:nil];
    }
    UIMenu *(^wrapped)(NSArray<UIMenuElement *> *) = ^UIMenu *(NSArray<UIMenuElement *> *suggested) {
        UIMenu *menu = actionProvider(suggested);
        return CodaLBAugmentMenu(menu);
    };
    return [self lb_configurationWithIdentifier:identifier
                                previewProvider:previewProvider
                                 actionProvider:wrapped];
}

@end

@interface UIButton (CodaListenBrainzMenuEntry)
- (void)lb_setMenu:(nullable UIMenu *)menu;
@end

@implementation UIButton (CodaListenBrainzMenuEntry)

- (void)lb_setMenu:(nullable UIMenu *)menu {
    UIMenu *updated = menu ? CodaLBAugmentMenu(menu) : nil;
    [self lb_setMenu:updated];
}

@end

static void CodaLBSwizzleClassMethod(Class cls, SEL originalSel, SEL swizzledSel) {
    Method original = cls ? class_getClassMethod(cls, originalSel) : NULL;
    Method swizzled = cls ? class_getClassMethod(cls, swizzledSel) : NULL;
    if (original && swizzled) method_exchangeImplementations(original, swizzled);
}

static void CodaLBSwizzleInstanceMethod(Class cls, SEL originalSel, SEL swizzledSel) {
    Method original = cls ? class_getInstanceMethod(cls, originalSel) : NULL;
    Method swizzled = cls ? class_getInstanceMethod(cls, swizzledSel) : NULL;
    if (original && swizzled) method_exchangeImplementations(original, swizzled);
}

static void CodaLBInstallLibraryMenuEntryHooks(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class menuClass = NSClassFromString(@"UIMenu");
        if (menuClass) {
            CodaLBSwizzleClassMethod(menuClass,
                                     @selector(menuWithTitle:image:identifier:options:children:),
                                     @selector(lb_menuWithTitle:image:identifier:options:children:));
            CodaLBSwizzleClassMethod(menuClass,
                                     @selector(menuWithChildren:),
                                     @selector(lb_menuWithChildren:));
            CodaLBSwizzleInstanceMethod(menuClass,
                                        @selector(initWithTitle:image:identifier:options:children:),
                                        @selector(lb_initWithTitle:image:identifier:options:children:));
        }
        Class configClass = NSClassFromString(@"UIContextMenuConfiguration");
        if (configClass) {
            CodaLBSwizzleClassMethod(configClass,
                                     @selector(configurationWithIdentifier:previewProvider:actionProvider:),
                                     @selector(lb_configurationWithIdentifier:previewProvider:actionProvider:));
        }
        Class buttonClass = NSClassFromString(@"UIButton");
        if (buttonClass) {
            CodaLBSwizzleInstanceMethod(buttonClass,
                                        @selector(setMenu:),
                                        @selector(lb_setMenu:));
        }
        NSLog(@"[CodaLB] library menu hooks installed (UIMenu=%p, config=%p, button=%p)",
              menuClass, configClass, buttonClass);
    });
}

#pragma mark - Swizzle + constructor

static void CodaLBSetNowPlayingInfo(id self, SEL _cmd, NSDictionary *info) {
    if (gOrigSetNowPlayingInfo) {
        ((void (*)(id, SEL, id))gOrigSetNowPlayingInfo)(self, _cmd, info);
    }
    NSDictionary *copy = [info isKindOfClass:[NSDictionary class]] ? [info copy] : nil;
    dispatch_async(dispatch_get_main_queue(), ^{
        [[CodaLBManager shared] observeInfo:copy];
    });
}

static void CodaLBInstallNowPlayingSwizzle(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class cls = NSClassFromString(@"MPNowPlayingInfoCenter");
        SEL sel = NSSelectorFromString(@"setNowPlayingInfo:");
        Method m = cls ? class_getInstanceMethod(cls, sel) : NULL;
        if (m) {
            gOrigSetNowPlayingInfo = (void *)method_getImplementation(m);
            method_setImplementation(m, (IMP)CodaLBSetNowPlayingInfo);
            NSLog(@"[CodaLB] MPNowPlayingInfoCenter setNowPlayingInfo: swizzled");
        } else {
            NSLog(@"[CodaLB] WARNING: setNowPlayingInfo: not found; falling back to 1s polling");
        }
    });
}

__attribute__((constructor)) static void CodaLBInit(void) {
    @autoreleasepool {
        NSString *exeName = [[NSProcessInfo processInfo] processName];
        if (![exeName isEqualToString:@"CodaIOS"]) {
            return;
        }
        CodaLBInstallNowPlayingSwizzle();
        CodaLBInstallLibraryMenuEntryHooks();
        dispatch_async(dispatch_get_main_queue(), ^{
            [[CodaLBManager shared] start];
        });
    }
}