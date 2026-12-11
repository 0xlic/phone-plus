/* Paneo's native macOS title-bar controls embedded inside bundled scrcpy's NSWindow.
 * Apache-2.0, like scrcpy.
 */
#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>
#include <stdlib.h>
#include <string.h>

#include "paneo_titlebar.h"

static NSString *
paneo_env_string(const char *name, NSString *fallback) {
    const char *val = getenv(name);
    if (!val || val[0] == '\0') {
        return fallback;
    }
    NSString *s = [NSString stringWithUTF8String:val];
    return s.length > 0 ? s : fallback;
}

static BOOL
paneo_env_flag(const char *name, BOOL fallback) {
    const char *val = getenv(name);
    if (!val || val[0] == '\0') {
        return fallback;
    }
    return strcmp(val, "1") == 0;
}

static NSImage *
paneo_symbol_image(NSString *name, CGFloat pointSize, NSFontWeight weight) {
    NSImage *img = [NSImage imageWithSystemSymbolName:name accessibilityDescription:nil];
    if (!img) {
        return nil;
    }
    NSImageSymbolConfiguration *cfg =
        [NSImageSymbolConfiguration configurationWithPointSize:pointSize weight:weight];
    return [img imageWithSymbolConfiguration:cfg];
}

@interface PaneoTitleBarButton : NSButton
@end

@implementation PaneoTitleBarButton
- (BOOL)acceptsFirstMouse:(NSEvent *)event {
    (void)event;
    return YES;
}
@end

@interface PaneoRecordingPillView : NSView
@property (nonatomic, strong) NSView *dotView;
@property (nonatomic, strong) NSTextField *timerLabel;
@property (nonatomic, strong) NSView *divider;
@property (nonatomic, strong) PaneoTitleBarButton *pauseResumeButton;
@property (nonatomic, strong) PaneoTitleBarButton *stopButton;
@property (nonatomic, strong) NSStackView *stack;
@property (nonatomic, assign) BOOL pulsing;
@property (nonatomic, copy) NSString *labelPause;
@property (nonatomic, copy) NSString *labelResume;
@property (nonatomic, copy) NSString *labelStop;
@property (nonatomic, copy) void (^onPauseResume)(void);
@property (nonatomic, copy) void (^onStop)(void);
- (void)applyState:(enum paneo_tb_rec_state)state elapsedMs:(uint64_t)elapsedMs showTimer:(BOOL)showTimer;
- (CGFloat)measuredWidthShowTimer:(BOOL)showTimer;
@end

@implementation PaneoRecordingPillView

- (BOOL)mouseDownCanMoveWindow {
    return NO;
}

- (instancetype)initWithFrame:(NSRect)frameRect {
    self = [super initWithFrame:frameRect];
    if (!self) {
        return nil;
    }
    self.wantsLayer = YES;
    self.layer.cornerRadius = PANEO_TB_BUTTON_SIZE / 2.0;
    self.layer.masksToBounds = YES;
    self.layer.borderWidth = 0.5;

    _dotView = [[NSView alloc] initWithFrame:NSZeroRect];
    _dotView.wantsLayer = YES;
    _dotView.layer.cornerRadius = 3.0;
    _dotView.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [_dotView.widthAnchor constraintEqualToConstant:6.0],
        [_dotView.heightAnchor constraintEqualToConstant:6.0],
    ]];

    _timerLabel = [NSTextField labelWithString:@"00:00"];
    _timerLabel.font = [NSFont monospacedDigitSystemFontOfSize:11.0 weight:NSFontWeightMedium];
    _timerLabel.textColor = [NSColor labelColor];
    _timerLabel.lineBreakMode = NSLineBreakByClipping;
    [_timerLabel setContentHuggingPriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];
    [_timerLabel setContentCompressionResistancePriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];

    _divider = [[NSView alloc] initWithFrame:NSZeroRect];
    _divider.wantsLayer = YES;
    _divider.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [_divider.widthAnchor constraintEqualToConstant:1.0],
        [_divider.heightAnchor constraintEqualToConstant:10.0],
    ]];

    _pauseResumeButton = [[PaneoTitleBarButton alloc] initWithFrame:NSZeroRect];
    [self configurePillButton:_pauseResumeButton symbol:@"pause.fill" pointSize:9.5 tint:[NSColor labelColor]];
    _pauseResumeButton.target = self;
    _pauseResumeButton.action = @selector(pauseResumeClicked:);

    _stopButton = [[PaneoTitleBarButton alloc] initWithFrame:NSZeroRect];
    [self configurePillButton:_stopButton symbol:@"stop.fill" pointSize:9.5 tint:[NSColor systemRedColor]];
    _stopButton.target = self;
    _stopButton.action = @selector(stopClicked:);

    _stack = [[NSStackView alloc] initWithFrame:NSZeroRect];
    _stack.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    _stack.alignment = NSLayoutAttributeCenterY;
    _stack.spacing = 4.0;
    _stack.edgeInsets = NSEdgeInsetsMake(0.0, 7.0, 0.0, 5.0);
    _stack.translatesAutoresizingMaskIntoConstraints = NO;
    [_stack addArrangedSubview:_dotView];
    [_stack addArrangedSubview:_timerLabel];
    [_stack addArrangedSubview:_divider];
    [_stack addArrangedSubview:_pauseResumeButton];
    [_stack addArrangedSubview:_stopButton];

    [self addSubview:_stack];
    [NSLayoutConstraint activateConstraints:@[
        [_stack.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [_stack.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [_stack.topAnchor constraintEqualToAnchor:self.topAnchor],
        [_stack.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
        [self.heightAnchor constraintEqualToConstant:PANEO_TB_BUTTON_SIZE],
    ]];

    _labelPause = @"Pause Recording";
    _labelResume = @"Resume Recording";
    _labelStop = @"Stop Recording";

    [self updateColors];
    return self;
}

- (void)configurePillButton:(NSButton *)button symbol:(NSString *)symbol pointSize:(CGFloat)pointSize tint:(NSColor *)tint {
    button.title = @"";
    button.bordered = NO;
    button.bezelStyle = NSBezelStyleRegularSquare;
    button.imagePosition = NSImageOnly;
    button.image = paneo_symbol_image(symbol, pointSize, NSFontWeightSemibold);
    button.contentTintColor = tint;
    button.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [button.widthAnchor constraintEqualToConstant:16.0],
        [button.heightAnchor constraintEqualToConstant:18.0],
    ]];
}

- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    [self updateColors];
}

- (void)updateColors {
    [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
        NSAppearanceName match = [self.effectiveAppearance bestMatchFromAppearancesWithNames:@[
            NSAppearanceNameAqua,
            NSAppearanceNameDarkAqua,
        ]];
        BOOL dark = [match isEqualToString:NSAppearanceNameDarkAqua];
        self.layer.backgroundColor = (dark
            ? [[NSColor whiteColor] colorWithAlphaComponent:0.11]
            : [[NSColor blackColor] colorWithAlphaComponent:0.07]).CGColor;
        self.layer.borderColor = (dark
            ? [[NSColor whiteColor] colorWithAlphaComponent:0.16]
            : [[NSColor blackColor] colorWithAlphaComponent:0.12]).CGColor;
        self.divider.layer.backgroundColor = [NSColor separatorColor].CGColor;
    }];
}

- (void)setPulsingActive:(BOOL)active {
    if (self.pulsing == active) {
        return;
    }
    self.pulsing = active;
    [self.dotView.layer removeAnimationForKey:@"pulse"];
    self.dotView.layer.opacity = 1.0f;
    if (!active || [NSWorkspace sharedWorkspace].accessibilityDisplayShouldReduceMotion) {
        return;
    }
    CABasicAnimation *anim = [CABasicAnimation animationWithKeyPath:@"opacity"];
    anim.fromValue = @(1.0);
    anim.toValue = @(0.28);
    anim.duration = 0.75;
    anim.autoreverses = YES;
    anim.repeatCount = HUGE_VALF;
    [self.dotView.layer addAnimation:anim forKey:@"pulse"];
}

- (void)applyState:(enum paneo_tb_rec_state)state elapsedMs:(uint64_t)elapsedMs showTimer:(BOOL)showTimer {
    char buf[32];
    paneo_titlebar_format_elapsed(elapsedMs, buf, sizeof(buf));
    NSString *formatted = [NSString stringWithUTF8String:buf];
    if (![self.timerLabel.stringValue isEqualToString:formatted]) {
        self.timerLabel.stringValue = formatted;
    }
    self.timerLabel.hidden = !showTimer;

    switch (state) {
        case PANEO_TB_REC_RECORDING:
            self.dotView.layer.backgroundColor = [NSColor systemRedColor].CGColor;
            [self setPulsingActive:YES];
            self.pauseResumeButton.image = paneo_symbol_image(@"pause.fill", 9.5, NSFontWeightSemibold);
            self.pauseResumeButton.toolTip = self.labelPause;
            [self.pauseResumeButton setAccessibilityLabel:self.labelPause];
            self.pauseResumeButton.enabled = YES;
            self.stopButton.toolTip = self.labelStop;
            [self.stopButton setAccessibilityLabel:self.labelStop];
            self.stopButton.enabled = YES;
            break;
        case PANEO_TB_REC_PAUSED:
            self.dotView.layer.backgroundColor = [NSColor systemOrangeColor].CGColor;
            [self setPulsingActive:NO];
            self.pauseResumeButton.image = paneo_symbol_image(@"play.fill", 9.5, NSFontWeightSemibold);
            self.pauseResumeButton.toolTip = self.labelResume;
            [self.pauseResumeButton setAccessibilityLabel:self.labelResume];
            self.pauseResumeButton.enabled = YES;
            self.stopButton.toolTip = self.labelStop;
            [self.stopButton setAccessibilityLabel:self.labelStop];
            self.stopButton.enabled = YES;
            break;
        case PANEO_TB_REC_STARTING:
        case PANEO_TB_REC_STOPPING:
            self.dotView.layer.backgroundColor = [NSColor secondaryLabelColor].CGColor;
            [self setPulsingActive:NO];
            self.pauseResumeButton.enabled = NO;
            self.stopButton.enabled = NO;
            break;
        case PANEO_TB_REC_IDLE:
            [self setPulsingActive:NO];
            break;
    }
}

- (CGFloat)measuredWidthShowTimer:(BOOL)showTimer {
    BOOL prev = self.timerLabel.hidden;
    self.timerLabel.hidden = !showTimer;
    [self layoutSubtreeIfNeeded];
    CGFloat width = ceil(self.fittingSize.width);
    self.timerLabel.hidden = prev;
    return MAX(width, showTimer ? 94.0 : 56.0);
}

- (void)pauseResumeClicked:(id)sender {
    (void)sender;
    if (self.onPauseResume) {
        self.onPauseResume();
    }
}

- (void)stopClicked:(id)sender {
    (void)sender;
    if (self.onStop) {
        self.onStop();
    }
}

@end

@interface PaneoTitleBarController : NSObject
@property (nonatomic, weak) NSWindow *window;
@property (nonatomic, strong) NSTitlebarAccessoryViewController *accessoryController;
@property (nonatomic, strong) NSView *containerView;
@property (nonatomic, strong) NSStackView *stack;
@property (nonatomic, strong) PaneoTitleBarButton *screenshotButton;
@property (nonatomic, strong) PaneoTitleBarButton *recordButton;
@property (nonatomic, strong) PaneoRecordingPillView *recordingPill;
@property (nonatomic, strong) PaneoTitleBarButton *resetButton;
@property (nonatomic, assign) BOOL canScreenshot;
@property (nonatomic, assign) BOOL canRecord;
@property (nonatomic, assign) BOOL hasReset;
@property (nonatomic, assign) BOOL screenshotBusy;
@property (nonatomic, assign) BOOL detached;
@property (nonatomic, assign) enum paneo_tb_rec_state recState;
@property (nonatomic, assign) uint64_t recElapsedMs;
@property (nonatomic, assign) uint64_t flashToken;
@property (nonatomic, copy) NSString *labelReset;
@property (nonatomic, copy) NSString *labelResetBlocked;
@property (nonatomic, assign) paneo_titlebar_action_fn onAction;
@property (nonatomic, assign) void *userdata;
- (instancetype)initWithWindow:(NSWindow *)window
                      onAction:(paneo_titlebar_action_fn)onAction
                      userdata:(void *)userdata;
- (void)setRecordingState:(enum paneo_tb_rec_state)state elapsedMs:(uint64_t)elapsedMs;
- (void)setScreenshotBusy:(BOOL)busy;
- (void)flashScreenshotSuccess;
- (void)detach;
@end

@implementation PaneoTitleBarController

- (instancetype)initWithWindow:(NSWindow *)window
                      onAction:(paneo_titlebar_action_fn)onAction
                      userdata:(void *)userdata {
    self = [super init];
    if (!self) {
        return nil;
    }
    _window = window;
    _onAction = onAction;
    _userdata = userdata;
    _canScreenshot = paneo_env_flag("PANEO_TITLEBAR_CAN_SCREENSHOT", YES);
    _canRecord = paneo_env_flag("PANEO_TITLEBAR_CAN_RECORD", YES);
    _hasReset = paneo_env_flag("PANEO_TITLEBAR_HAS_RESET", NO);
    _recState = PANEO_TB_REC_IDLE;
    _recElapsedMs = 0;

    NSString *labelShot = paneo_env_string("PANEO_TB_L_SCREENSHOT", @"Take Screenshot");
    NSString *labelRec = paneo_env_string("PANEO_TB_L_RECORD", @"Start Recording");
    NSString *labelPause = paneo_env_string("PANEO_TB_L_PAUSE", @"Pause Recording");
    NSString *labelResume = paneo_env_string("PANEO_TB_L_RESUME", @"Resume Recording");
    NSString *labelStop = paneo_env_string("PANEO_TB_L_STOP", @"Stop Recording");
    _labelReset = paneo_env_string("PANEO_TB_L_RESET", @"Reset to Default Size");
    _labelResetBlocked = paneo_env_string("PANEO_TB_L_RESET_BLOCKED", @"Stop recording before resetting window size");

    _screenshotButton = [[PaneoTitleBarButton alloc] initWithFrame:NSZeroRect];
    [self configureIconButton:_screenshotButton symbol:@"camera" label:labelShot];
    _screenshotButton.enabled = _canScreenshot;
    _screenshotButton.target = self;
    _screenshotButton.action = @selector(screenshotPressed:);

    _recordButton = [[PaneoTitleBarButton alloc] initWithFrame:NSZeroRect];
    [self configureIconButton:_recordButton symbol:@"record.circle" label:labelRec];
    _recordButton.enabled = _canRecord;
    _recordButton.target = self;
    _recordButton.action = @selector(recordPressed:);

    _recordingPill = [[PaneoRecordingPillView alloc] initWithFrame:NSZeroRect];
    _recordingPill.labelPause = labelPause;
    _recordingPill.labelResume = labelResume;
    _recordingPill.labelStop = labelStop;
    _recordingPill.hidden = YES;
    PaneoTitleBarController * __weak weakSelf = self;
    _recordingPill.onPauseResume = ^{
        [weakSelf pauseResumePressed];
    };
    _recordingPill.onStop = ^{
        [weakSelf stopPressed];
    };

    _stack = [[NSStackView alloc] initWithFrame:NSZeroRect];
    _stack.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    _stack.alignment = NSLayoutAttributeCenterY;
    _stack.spacing = PANEO_TB_CONTROL_SPACING;
    _stack.translatesAutoresizingMaskIntoConstraints = NO;
    [_stack addArrangedSubview:_screenshotButton];
    [_stack addArrangedSubview:_recordButton];
    [_stack addArrangedSubview:_recordingPill];

    if (_hasReset) {
        _resetButton = [[PaneoTitleBarButton alloc] initWithFrame:NSZeroRect];
        [self configureIconButton:_resetButton symbol:@"arrow.counterclockwise" label:_labelReset];
        _resetButton.target = self;
        _resetButton.action = @selector(resetPressed:);
        [_stack addArrangedSubview:_resetButton];
    }

    CGFloat barHeight = [self currentTitleBarHeight];
    _containerView = [[NSView alloc] initWithFrame:NSMakeRect(0.0, 0.0, 74.0 + PANEO_TB_RIGHT_INSET, barHeight)];
    [_containerView addSubview:_stack];
    [NSLayoutConstraint activateConstraints:@[
        [_stack.trailingAnchor constraintEqualToAnchor:_containerView.trailingAnchor constant:-PANEO_TB_RIGHT_INSET],
        [_stack.centerYAnchor constraintEqualToAnchor:_containerView.centerYAnchor],
        [_stack.heightAnchor constraintEqualToConstant:PANEO_TB_BUTTON_SIZE],
    ]];

    _accessoryController = [[NSTitlebarAccessoryViewController alloc] init];
    _accessoryController.layoutAttribute = NSLayoutAttributeRight;
    _accessoryController.view = _containerView;
    [window addTitlebarAccessoryViewController:_accessoryController];

    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserver:self selector:@selector(windowGeometryChanged:) name:NSWindowDidResizeNotification object:window];
    [nc addObserver:self selector:@selector(windowGeometryChanged:) name:NSWindowDidChangeScreenNotification object:window];
    [nc addObserver:self selector:@selector(windowGeometryChanged:) name:NSWindowDidEnterFullScreenNotification object:window];
    [nc addObserver:self selector:@selector(windowGeometryChanged:) name:NSWindowDidExitFullScreenNotification object:window];

    [self relayout];
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)configureIconButton:(NSButton *)button symbol:(NSString *)symbol label:(NSString *)label {
    button.title = @"";
    button.bezelStyle = NSBezelStyleAccessoryBarAction;
    button.imagePosition = NSImageOnly;
    button.image = paneo_symbol_image(symbol, 13.0, NSFontWeightMedium);
    button.toolTip = label;
    [button setAccessibilityLabel:label];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [button.widthAnchor constraintEqualToConstant:PANEO_TB_BUTTON_SIZE],
        [button.heightAnchor constraintEqualToConstant:PANEO_TB_BUTTON_SIZE],
    ]];
}

- (CGFloat)currentTitleBarHeight {
    NSWindow *win = self.window;
    if (!win) {
        return 28.0;
    }
    CGFloat h = win.frame.size.height - win.contentLayoutRect.size.height;
    return h >= PANEO_TB_BUTTON_SIZE ? h : 28.0;
}

- (void)windowGeometryChanged:(NSNotification *)note {
    (void)note;
    [self relayout];
}

- (void)updateResetEnabledState {
    if (!self.resetButton) {
        return;
    }
    BOOL blocked = paneo_tb_rec_is_active(self.recState);
    self.resetButton.enabled = !blocked;
    self.resetButton.toolTip = blocked ? self.labelResetBlocked : self.labelReset;
}

- (void)relayout {
    if (self.detached) {
        return;
    }
    NSWindow *win = self.window;
    if (!win) {
        return;
    }
    BOOL titled = (win.styleMask & NSWindowStyleMaskTitled) != 0;
    CGFloat targetWidth = win.frame.size.width;
    CGFloat barHeight = [self currentTitleBarHeight];

    BOOL recActive = paneo_tb_rec_is_active(self.recState);
    double pillWithTimer = 0.0;
    double pillCompact = 0.0;
    if (recActive) {
        [self.recordingPill applyState:self.recState elapsedMs:self.recElapsedMs showTimer:YES];
        pillWithTimer = [self.recordingPill measuredWidthShowTimer:YES];
        pillCompact = [self.recordingPill measuredWidthShowTimer:NO];
    }

    struct paneo_tb_layout layout;
    BOOL fits = titled && paneo_titlebar_layout_fit(
        targetWidth,
        recActive,
        self.hasReset,
        pillWithTimer,
        pillCompact,
        &layout
    );

    if (!fits) {
        if (!self.accessoryController.hidden) {
            self.accessoryController.hidden = YES;
        }
        NSSize zeroSize = NSMakeSize(0.0, barHeight);
        if (!NSEqualSizes(self.containerView.frame.size, zeroSize)) {
            [self.containerView setFrameSize:zeroSize];
        }
        return;
    }

    self.screenshotButton.hidden = !layout.show_screenshot;
    self.recordButton.hidden = !layout.show_record;
    self.recordingPill.hidden = !recActive;
    if (recActive) {
        [self.recordingPill applyState:self.recState elapsedMs:self.recElapsedMs showTimer:layout.show_timer];
    }
    if (self.resetButton) {
        self.resetButton.hidden = !layout.show_reset;
    }
    if (self.accessoryController.hidden) {
        self.accessoryController.hidden = NO;
    }

    NSSize desiredSize = NSMakeSize(ceil(layout.total_width + PANEO_TB_RIGHT_INSET), barHeight);
    if (!NSEqualSizes(self.containerView.frame.size, desiredSize)) {
        [self.containerView setFrameSize:desiredSize];
    }
    [self.containerView layoutSubtreeIfNeeded];
    [CATransaction flush];
}

- (void)setRecordingState:(enum paneo_tb_rec_state)state elapsedMs:(uint64_t)elapsedMs {
    if (self.detached) {
        return;
    }
    BOOL changed = (self.recState != state) || ((self.recElapsedMs / 1000) != (elapsedMs / 1000));
    self.recState = state;
    self.recElapsedMs = elapsedMs;
    if (!changed) {
        return;
    }
    [self updateResetEnabledState];
    [self relayout];
}

- (void)setScreenshotBusy:(BOOL)busy {
    if (self.detached) {
        return;
    }
    _screenshotBusy = busy;
    self.screenshotButton.enabled = self.canScreenshot && !busy;
    [CATransaction flush];
}

- (void)flashScreenshotSuccess {
    if (self.detached) {
        return;
    }
    self.flashToken += 1;
    uint64_t token = self.flashToken;
    self.screenshotButton.image = paneo_symbol_image(@"checkmark", 12.5, NSFontWeightSemibold);
    self.screenshotButton.contentTintColor = [NSColor systemGreenColor];
    [CATransaction flush];

    PaneoTitleBarController * __weak weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.85 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        PaneoTitleBarController *strongSelf = weakSelf;
        if (!strongSelf || strongSelf.detached || strongSelf.flashToken != token) {
            return;
        }
        strongSelf.screenshotButton.image = paneo_symbol_image(@"camera", 13.0, NSFontWeightMedium);
        strongSelf.screenshotButton.contentTintColor = nil;
        [CATransaction flush];
    });
}

- (void)emitAction:(const char *)action {
    if (self.detached || !self.onAction) {
        return;
    }
    self.onAction(action, self.userdata);
}

- (void)screenshotPressed:(id)sender {
    (void)sender;
    if (!self.canScreenshot || self.screenshotBusy) {
        return;
    }
    [self emitAction:"screenshot"];
}

- (void)recordPressed:(id)sender {
    (void)sender;
    if (!self.canRecord || self.recState != PANEO_TB_REC_IDLE) {
        return;
    }
    [self emitAction:"record_start"];
}

- (void)pauseResumePressed {
    if (self.recState == PANEO_TB_REC_RECORDING) {
        [self emitAction:"record_pause"];
    } else if (self.recState == PANEO_TB_REC_PAUSED) {
        [self emitAction:"record_resume"];
    }
}

- (void)stopPressed {
    if (self.recState == PANEO_TB_REC_RECORDING || self.recState == PANEO_TB_REC_PAUSED) {
        [self emitAction:"record_stop"];
    }
}

- (void)resetPressed:(id)sender {
    (void)sender;
    if (paneo_tb_rec_is_active(self.recState)) {
        return;
    }
    [self emitAction:"reset"];
}

- (void)detach {
    if (self.detached) {
        return;
    }
    self.detached = YES;
    self.onAction = NULL;
    self.userdata = NULL;
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    NSWindow *win = self.window;
    if (win && self.accessoryController) {
        NSUInteger idx = [win.titlebarAccessoryViewControllers indexOfObjectIdenticalTo:self.accessoryController];
        if (idx != NSNotFound) {
            [win removeTitlebarAccessoryViewControllerAtIndex:idx];
        }
    }
    self.accessoryController = nil;
    self.window = nil;
}

@end

struct paneo_titlebar {
    void *controller;
};

struct paneo_titlebar *
paneo_titlebar_create(SDL_Window *window,
                      paneo_titlebar_action_fn on_action,
                      void *userdata) {
    if (!window || !paneo_env_flag("PANEO_TITLEBAR_CONTROLS", NO)) {
        return NULL;
    }
    @autoreleasepool {
        SDL_PropertiesID props = SDL_GetWindowProperties(window);
        if (!props) {
            return NULL;
        }
        NSWindow *nsWindow = (__bridge NSWindow *)SDL_GetPointerProperty(
            props, SDL_PROP_WINDOW_COCOA_WINDOW_POINTER, NULL);
        if (!nsWindow || (nsWindow.styleMask & NSWindowStyleMaskTitled) == 0) {
            return NULL;
        }
        SDL_SetWindowMinimumSize(window, PANEO_WINDOW_MIN_DIMENSION, PANEO_WINDOW_MIN_DIMENSION);
        struct paneo_titlebar *tb = calloc(1, sizeof(*tb));
        if (!tb) {
            return NULL;
        }
        PaneoTitleBarController *ctrl =
            [[PaneoTitleBarController alloc] initWithWindow:nsWindow
                                                   onAction:on_action
                                                   userdata:userdata];
        if (!ctrl) {
            free(tb);
            return NULL;
        }
        tb->controller = (void *)CFBridgingRetain(ctrl);
        return tb;
    }
}

void
paneo_titlebar_set_recording(struct paneo_titlebar *tb,
                             enum paneo_tb_rec_state state,
                             uint64_t elapsed_ms) {
    if (!tb || !tb->controller) {
        return;
    }
    @autoreleasepool {
        PaneoTitleBarController *ctrl = (__bridge PaneoTitleBarController *)tb->controller;
        [ctrl setRecordingState:state elapsedMs:elapsed_ms];
    }
}

void
paneo_titlebar_set_screenshot_busy(struct paneo_titlebar *tb, bool busy) {
    if (!tb || !tb->controller) {
        return;
    }
    @autoreleasepool {
        PaneoTitleBarController *ctrl = (__bridge PaneoTitleBarController *)tb->controller;
        [ctrl setScreenshotBusy:busy ? YES : NO];
    }
}

void
paneo_titlebar_flash_screenshot_success(struct paneo_titlebar *tb) {
    if (!tb || !tb->controller) {
        return;
    }
    @autoreleasepool {
        PaneoTitleBarController *ctrl = (__bridge PaneoTitleBarController *)tb->controller;
        [ctrl flashScreenshotSuccess];
    }
}

void
paneo_titlebar_destroy(struct paneo_titlebar *tb) {
    if (!tb) {
        return;
    }
    @autoreleasepool {
        if (tb->controller) {
            PaneoTitleBarController *ctrl = CFBridgingRelease(tb->controller);
            tb->controller = NULL;
            [ctrl detach];
        }
    }
    free(tb);
}
