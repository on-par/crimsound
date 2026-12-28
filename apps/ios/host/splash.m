// The splash: the icon's needle swings into the red, its pulse runs along below, and the name appears. The app
// starts beneath it meanwhile, so it costs no time of its own but what it is on screen. Its background is that of
// the launch screen, Launch in Assets.xcassets, and of the first page.
#import "splash.h"

static const CGFloat Side = 132;
static const CFTimeInterval Swing = 0.75, Stay = 1.35, Leave = 0.3;

static UIColor *hex(uint32_t rgb) {
    return [UIColor colorWithRed:(rgb >> 16 & 255) / 255.0 green:(rgb >> 8 & 255) / 255.0 blue:(rgb & 255) / 255.0 alpha:1];
}

@interface SplashView : UIView
@end

@implementation SplashView {
    UIView *_sign;
    UILabel *_name;
    CAShapeLayer *_needle, *_pulse;
    BOOL _still, _going;
}

- (CAShapeLayer *)line:(UIBezierPath *)path color:(uint32_t)rgb width:(CGFloat)width {
    CAShapeLayer *l = [CAShapeLayer layer];
    l.path = path.CGPath;
    l.strokeColor = hex(rgb).CGColor;
    l.fillColor = nil;
    l.lineWidth = width;
    l.lineCap = kCALineCapRound;
    l.lineJoin = kCALineJoinRound;
    [_sign.layer addSublayer:l];
    return l;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    _still = UIAccessibilityIsReduceMotionEnabled();
    self.backgroundColor = hex(0x111317);
    self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.isAccessibilityElement = YES;
    self.accessibilityLabel = @"CrimSound";
    _sign = [[UIView alloc] initWithFrame:CGRectMake(0, 0, Side, Side)];
    [self addSubview:_sign];

    // The same shapes as draw_logo in ../src/home/home_view.blood.
    CGPoint hub = CGPointMake(Side * 0.49, Side * 0.55);
    CGFloat r = Side * 0.36;
    [self line:[UIBezierPath bezierPathWithArcCenter:hub radius:r startAngle:M_PI * 1.02 endAngle:M_PI * 1.66 clockwise:YES] color:0x4b515c width:7];
    [self line:[UIBezierPath bezierPathWithArcCenter:hub radius:r startAngle:M_PI * 1.71 endAngle:M_PI * 1.98 clockwise:YES] color:0xe53935 width:7];
    // The needle points up and is turned, so that it can swing around the hub.
    UIBezierPath *up = [UIBezierPath bezierPath];
    [up moveToPoint:CGPointZero];
    [up addLineToPoint:CGPointMake(0, -Side * 0.37)];
    _needle = [self line:up color:0xe53935 width:7];
    _needle.position = hub;
    _needle.transform = CATransform3DMakeRotation(M_PI * 0.19, 0, 0, 1);
    static const CGFloat at[][2] = { { 0.02, 0.80 }, { 0.20, 0.80 }, { 0.26, 0.71 }, { 0.32, 0.88 }, { 0.38, 0.64 }, { 0.44, 0.94 }, { 0.50, 0.74 }, { 0.55, 0.80 }, { 0.98, 0.80 } };
    UIBezierPath *beat = [UIBezierPath bezierPath];
    [beat moveToPoint:CGPointMake(at[0][0] * Side, at[0][1] * Side)];
    for (size_t i = 1; i < sizeof at / sizeof *at; i++) [beat addLineToPoint:CGPointMake(at[i][0] * Side, at[i][1] * Side)];
    _pulse = [self line:beat color:0xff6b66 width:5];

    _name = [UILabel new];
    _name.attributedText = [[NSAttributedString alloc] initWithString:@"CrimSound" attributes:@{
        NSFontAttributeName : [UIFont systemFontOfSize:36 weight:UIFontWeightBold], NSForegroundColorAttributeName : hex(0xf2f4f8) }];
    [_name sizeToFit];
    [self addSubview:_name];
    [self addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(go)]];
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat x = CGRectGetMidX(self.bounds), y = CGRectGetMidY(self.bounds);
    _sign.center = CGPointMake(x, y - 36);
    _name.center = CGPointMake(x, y + Side * 0.5 + 8);
}

- (void)play {
    if (!_still) {
        CAKeyframeAnimation *swing = [CAKeyframeAnimation animationWithKeyPath:@"transform.rotation.z"];
        swing.values = @[ @(-M_PI * 0.46), @(M_PI * 0.27), @(M_PI * 0.14), @(M_PI * 0.19) ];
        swing.keyTimes = @[ @0, @0.6, @0.82, @1 ];
        swing.duration = Swing;
        CAMediaTimingFunction *ease = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        swing.timingFunctions = @[ ease, ease, ease ];
        [_needle addAnimation:swing forKey:@"swing"];
        CABasicAnimation *run = [CABasicAnimation animationWithKeyPath:@"strokeEnd"];
        run.fromValue = @0;
        run.toValue = @1;
        run.duration = Swing;
        [_pulse addAnimation:run forKey:@"run"];
        _name.alpha = 0;
        _name.transform = CGAffineTransformMakeTranslation(0, 10);
        [UIView animateWithDuration:0.45 delay:0.25 options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction animations:^{
            self->_name.alpha = 1;
            self->_name.transform = CGAffineTransformIdentity;
        } completion:nil];
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(Stay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [self go]; });
}

- (void)go {
    if (_going) return;
    _going = YES;
    self.userInteractionEnabled = NO;
    [UIView animateWithDuration:Leave animations:^{
        self.alpha = 0;
        if (!self->_still) self->_sign.transform = CGAffineTransformMakeScale(1.15, 1.15);
    } completion:^(BOOL done) {
        (void)done;
        [self removeFromSuperview];
        UIAccessibilityPostNotification(UIAccessibilityScreenChangedNotification, nil);
    }];
}
@end

void splash_over(UIWindow *window) {
    SplashView *view = [[SplashView alloc] initWithFrame:window.bounds];
    [window addSubview:view];
    [view play];
}
