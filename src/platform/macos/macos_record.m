/*
 * macos_record.m
 *
 * Native host for the shared recording toolbar. ScreenCaptureKit sends selected
 * pixels directly to AVAssetWriter. Only GIF maps the pixels to the CPU.
 */

#import "macos_platform.h"
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <Carbon/Carbon.h>

/* A timer can see the physical button change before AppKit dispatches
 * the event. Let this window handle its own pending press or release. */
static BOOL queued_button(NSWindow *window, NSEventMask mask) {
    NSEvent *event = [NSApp nextEventMatchingMask:mask untilDate:nil inMode:NSDefaultRunLoopMode dequeue:NO];
    return event.window == window;
}

/* A nonactivating panel cannot rely on flagsChanged: while another app
 * has focus. Watch Option only while the pointer is over the controls. */
@implementation SnipFloatingBar {
    NSTimer *_watch;
    NSPoint _grab;
    BOOL _dragging, _option;
}

- (BOOL)isFlipped { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event { (void)event; return YES; }

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    for (NSTrackingArea *area in self.trackingAreas) [self removeTrackingArea:area];
    NSTrackingAreaOptions options = NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited |
                                     NSTrackingActiveAlways | NSTrackingInVisibleRect;
    [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:self.bounds options:options owner:self userInfo:nil]];
}

- (NSCursor *)barCursorAt:(NSPoint)point { (void)point; return NSCursor.arrowCursor; }

- (void)stopWatching {
    [_watch invalidate];
    _watch = nil;
    _dragging = _option = NO;
    if (self.window.visible) [self barCursorAt:NSMakePoint(-1, -1)];
    [NSCursor.arrowCursor set];
}

- (void)viewWillMoveToWindow:(NSWindow *)window {
    if (!window && _watch) [self stopWatching];
    [super viewWillMoveToWindow:window];
}

- (void)hoverAt:(NSPoint)point flags:(NSEventModifierFlags)flags {
    if (_dragging) return;
    NSPoint local = [self convertPoint:point fromView:nil];
    if (!NSPointInRect(local, self.bounds)) return [self stopWatching];
    _option = (flags & NSEventModifierFlagOption) != 0;
    NSCursor *cursor = [self barCursorAt:_option ? NSMakePoint(-1, -1) : local];
    [(_option ? NSCursor.openHandCursor : cursor) set];
    if (!_watch) _watch = [NSTimer scheduledTimerWithTimeInterval:0.032 target:self
        selector:@selector(checkPointer:) userInfo:nil repeats:YES];
}

- (void)checkPointer:(NSTimer *)timer {
    (void)timer;
    NSWindow *panel = self.window;
    if (!panel.visible || panel.ignoresMouseEvents) return [self stopWatching];
    if (_dragging) {
        if (!(NSEvent.pressedMouseButtons & 1) && !queued_button(panel, NSEventMaskLeftMouseUp))
            [self endBarDrag:nil];
    } else if (_option != ((NSEvent.modifierFlags & NSEventModifierFlagOption) != 0)) {
        [self hoverAt:panel.mouseLocationOutsideOfEventStream flags:NSEvent.modifierFlags];
    }
}

- (void)mouseMoved:(NSEvent *)event { [self hoverAt:event.locationInWindow flags:event.modifierFlags]; }
- (void)mouseEntered:(NSEvent *)event { [self mouseMoved:event]; }
- (void)mouseExited:(NSEvent *)event { (void)event; if (!_dragging) [self stopWatching]; }

- (void)flagsChanged:(NSEvent *)event {
    if (_watch) [self hoverAt:self.window.mouseLocationOutsideOfEventStream flags:event.modifierFlags];
    [super flagsChanged:event];
}

- (BOOL)beginBarDrag:(NSEvent *)event background:(BOOL)background {
    if (!background && !(event.modifierFlags & NSEventModifierFlagOption)) return NO;
    [self hoverAt:event.locationInWindow flags:NSEventModifierFlagOption];
    _grab = event.locationInWindow;
    _dragging = YES;
    [NSCursor.closedHandCursor set];
    return YES;
}

- (void)mouseDragged:(NSEvent *)event {
    if (!_dragging) return [self mouseMoved:event];
    NSPoint p = NSEvent.mouseLocation;
    _placed = YES;
    [self.window setFrameOrigin:NSMakePoint(p.x - _grab.x, p.y - _grab.y)];
    [NSCursor.closedHandCursor set];
}

- (BOOL)endBarDrag:(NSEvent *)event {
    if (!_dragging) return NO;
    _dragging = NO;
    NSWindow *panel = self.window;
    if (event) {
        /* A queued release may refer to the panel's previous position. */
        CGEventRef raw = event.CGEvent;
        NSPoint p = raw ? CGEventGetLocation(raw) : [panel convertPointToScreen:event.locationInWindow];
        if (raw) p.y = NSMaxY(NSScreen.screens.firstObject.frame) - p.y;
        NSPoint end = NSMakePoint(p.x - _grab.x, p.y - _grab.y);
        if (!NSEqualPoints(end, panel.frame.origin)) {
            _placed = YES;
            [panel setFrameOrigin:end];
        }
    }
    NSRect r = panel.frame;
    NSRect work = (panel.screen ?: NSScreen.mainScreen).visibleFrame;
    NSPoint pos = NSMakePoint(fmax(NSMinX(work), fmin(NSMinX(r), NSMaxX(work) - NSWidth(r))),
                              fmax(NSMinY(work), fmin(NSMinY(r), NSMaxY(work) - NSHeight(r))));
    if (!NSEqualPoints(pos, r.origin)) [panel setFrameOrigin:pos];
    [self hoverAt:panel.mouseLocationOutsideOfEventStream flags:NSEvent.modifierFlags];
    return YES;
}

@end

/* The ready bar takes local keys only. A live recording must leave keyboard
 * focus with the application being recorded. */
@interface SnipRecordPanel : NSPanel
@end

@implementation SnipRecordPanel
- (BOOL)canBecomeKeyWindow { return self.contentView.acceptsFirstResponder; }
@end

/* Only simultaneous capture needs a buffer. Match each PCM frame by host
 * timestamp, allowing either device to lead by 100 ms. */
enum { AudioRate = 48000, MixFrames = 16384, MixLead = AudioRate / 10 };
typedef struct {
    int64_t head, end[2];
    float frames[MixFrames][2];
} AudioMix;

@interface SnipRecordView : SnipFloatingBar <SCStreamOutput, SCStreamDelegate, AVCaptureAudioDataOutputSampleBufferDelegate> {
    snip_record_bar_t _bar;
    snip_settings_t _prefs;
    NSScreen *_screen;
    NSRect _region, _screenFrame, _selection;
    NSPanel *_guide[4], *_popup, *_pan;
    NSPanel *_panel;
    NSTimer *_timer;
    CGFloat _scale;
    uint64_t _firstFrameMs;

    SCStream *_stream;
    SCStreamConfiguration *_config;
    SCContentFilter *_filter;
    BOOL _updating, _moved, _resumeRequested;
    CMTime _awaited;
    NSString *_folder, *_stem;
    NSURL *_file;
    BOOL _streamPending, _discard, _quitting, _noticesPaused;

    /* Writer state and media timing are owned by the serial sample queue. */
    dispatch_queue_t _queue;
    AVCaptureSession *_mic;
    AudioMix *_mix;
    CMAudioFormatDescriptionRef _mixFormat;
    AVAssetWriter *_writer;
    AVAssetWriterInput *_video, *_audio;
    AVAssetWriterInputPixelBufferAdaptor *_adaptor;
    CVPixelBufferRef _tail;
    CMBlockBufferRef _silence;
    FILE *_gifFile;
    CMTime _origin, _cut, _pauseTime, _last, _after;
    BOOL _gif, _paused, _muted, _failed, _closed, _pending;
}
- (void)present:(NSScreen *)screen region:(snip_rect_t)region gif:(BOOL)gif;
- (void)finish:(BOOL)discard;
- (void)stopStream;
- (void)showRecording;
- (BOOL)requestQuit;
- (void)performAction:(int)action;
- (int)recordingState;
- (void)panChanged;
- (NSRect)frameSelection;
- (void)dragFrame:(int)edges selection:(NSRect)r dx:(CGFloat)dx dy:(CGFloat)dy;
- (void)positionBar;
- (void)updateFrame;
- (BOOL)wantsPan:(NSEventModifierFlags)flags;
- (void)checkPan;
- (void)updatePopup;
- (void)resumeVideo;
- (void)setStreamPaused:(BOOL)pause;
@end

static SnipRecordView *g_recording;
static bool stop_available;
/* The host owns Carbon registration. The standalone encoder has none. */
bool (*macos_pause_shortcut)(bool enable);

static CMTime host_time(void) {
    return CMClockGetTime(CMClockGetHostTimeClock());
}

/* H.264 consumes 4:2:0 directly. GIF needs packed pixels and ScreenCaptureKit
 * draws click rings only in BGRA, even when the cursor is toggled mid-take. */
static OSType recording_format(bool gif, bool clicks) {
    return gif || clicks ? kCVPixelFormatType_32BGRA : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
}

/* Four thin guides leave the interior untouched. A separate nonactivating
 * panel receives Option-drags without making the guides part of the movie. */
enum { EdgeLeft = 1, EdgeBottom = 2, EdgeRight = 4, EdgeTop = 8, EdgeMove = 15 };

@interface SnipRecordEdge : NSView {
@package
    __weak SnipRecordView *_owner;
    int _side, _drag;
    int _guideStyle;
}
@end

static NSColor *accent(void) {
    return [NSColor colorWithSRGBRed:26/255.0 green:140/255.0 blue:1 alpha:1];
}

@implementation SnipRecordEdge {
    NSPoint _start;
    NSRect _selection;
}

- (BOOL)acceptsFirstMouse:(NSEvent *)event { (void)event; return YES; }

- (void)resetCursorRects {
    if (_side == EdgeMove) {
        [self addCursorRect:self.bounds cursor:_drag ? NSCursor.closedHandCursor : NSCursor.openHandCursor];
        return;
    }
    if (_guideStyle != SNIP_GUIDE_EDITABLE) return;
    BOOL horizontal = _side == EdgeTop || _side == EdgeBottom;
    [self addCursorRect:self.bounds cursor:horizontal ? NSCursor.resizeUpDownCursor : NSCursor.resizeLeftRightCursor];
    if (_side == EdgeTop) {
        [self addCursorRect:NSInsetRect(self.bounds, NSWidth(self.bounds) / 3, 0) cursor:NSCursor.openHandCursor];
    }
}

- (void)mouseDown:(NSEvent *)event {
    if (_side == EdgeMove) {
        if (![_owner wantsPan:event.modifierFlags]) return [_owner checkPan];
        [NSCursor.closedHandCursor set];
    } else if (_guideStyle != SNIP_GUIDE_EDITABLE) return;
    _selection = [_owner frameSelection];
    _start = [self.window convertPointToScreen:event.locationInWindow];
    _drag = _side;
    if (_side == EdgeMove) {
        [_owner panChanged];
        return;
    }
    if (_side == EdgeTop && fabs(_start.x - NSMidX(_selection)) <= NSWidth(_selection) / 6) _drag = EdgeMove;
    else if (_side == EdgeTop || _side == EdgeBottom) {
        if (_start.x < NSMinX(_selection) + 18) _drag |= EdgeLeft;
        else if (_start.x >= NSMaxX(_selection) - 18) _drag |= EdgeRight;
    } else {
        if (_start.y < NSMinY(_selection) + 18) _drag |= EdgeBottom;
        else if (_start.y >= NSMaxY(_selection) - 18) _drag |= EdgeTop;
    }
}

- (void)mouseDragged:(NSEvent *)event {
    if (!_drag || (_guideStyle != SNIP_GUIDE_EDITABLE && _side != EdgeMove)) return;
    NSPoint p = [self.window convertPointToScreen:event.locationInWindow];
    [_owner dragFrame:_drag selection:_selection dx:p.x - _start.x dy:p.y - _start.y];
    if (_side == EdgeMove) [NSCursor.closedHandCursor set];
}

- (void)mouseUp:(NSEvent *)event {
    if (_side == EdgeMove && _drag) [self mouseDragged:event];
    _drag = 0;
    if (_side == EdgeMove) {
        [_owner panChanged];
        [_owner checkPan];
    }
}

- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    if (_side == EdgeMove) return;
    NSRect r = self.bounds;
    BOOL edit = _guideStyle == SNIP_GUIDE_EDITABLE;
    BOOL paused = _guideStyle == SNIP_GUIDE_PAUSED;
    NSColor *base = edit ? NSColor.whiteColor : [NSColor colorWithWhite:0.23 alpha:1];
    [base setFill];
    NSRectFill(r);
    NSColor *ink = edit ? accent() : paused ? [NSColor colorWithSRGBRed:0.96 green:0.65 blue:0.14 alpha:1] :
        _guideStyle == SNIP_GUIDE_WAITING ? accent() : [NSColor colorWithSRGBRed:0.90 green:0.28 blue:0.30 alpha:1];
    [ink setFill];
    if (!edit && !paused) {
        NSRectFill(r);
        return;
    }
    BOOL horizontal = _side == EdgeTop || _side == EdgeBottom;
    CGFloat length = horizontal ? NSWidth(r) : NSHeight(r);
    CGFloat width = horizontal ? NSHeight(r) : NSWidth(r);
    if (edit) {
        CGFloat pad = MIN(16, length / 4);
        NSRectClip(NSInsetRect(r, horizontal ? pad : 0, horizontal ? 0 : pad));
    }
    NSBezierPath *path = NSBezierPath.bezierPath;
    for (CGFloat i = -16; i < length; i += 16) {
        [path moveToPoint:horizontal ? NSMakePoint(i, 0) : NSMakePoint(0, i)];
        [path relativeLineToPoint:horizontal ? NSMakePoint(8, 0) : NSMakePoint(0, 8)];
        [path relativeLineToPoint:NSMakePoint(width, width)];
        [path relativeLineToPoint:horizontal ? NSMakePoint(-8, 0) : NSMakePoint(0, -8)];
        [path closePath];
    }
    [path fill];
}
@end

static NSPanel *auxiliary_panel(NSInteger level) {
    NSPanel *p = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 1, 1)
        styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
        backing:NSBackingStoreBuffered defer:NO];
    p.level = level;
    p.hidesOnDeactivate = NO;
    p.collectionBehavior = NSWindowCollectionBehaviorFullScreenAuxiliary;
    p.hasShadow = NO;
    return p;
}


@implementation SnipRecordView

- (BOOL)acceptsFirstResponder { return !_bar.live && _bar.phase != SNIP_REC_FINALIZING; }

- (void)keyDown:(NSEvent *)event {
    NSEventModifierFlags mods = NSEventModifierFlagCommand | NSEventModifierFlagControl |
                                NSEventModifierFlagOption | NSEventModifierFlagShift;
    if (NSApp.active && _panel.keyWindow && self.acceptsFirstResponder && !(event.modifierFlags & mods)) {
        if (event.keyCode == kVK_Escape || event.keyCode == kVK_Return || event.keyCode == kVK_ANSI_KeypadEnter) {
            if (!event.isARepeat) [self performAction:event.keyCode == kVK_Escape ? SNIP_REC_CANCEL : SNIP_REC_START];
            return;
        }
    }
    [super keyDown:event];
}

/* Both native hosts share control geometry and icon rendering. */
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    snip_size_t size = snip_core_record_size(&_bar, _scale);
    int w = size.width, h = size.height;
    if (w <= 0 || h <= 0) return;
    uint32_t *pixels = malloc((size_t)w * h * 4);
    if (!pixels) return;
    snip_core_record_bar(&_bar, _scale, 0, 0, pixels);
    CGImageRef image = macos_create_cgimage_from_bgra(pixels, w, h, w);
    free(pixels);
    if (!image) return;
    CGContextRef dc = NSGraphicsContext.currentContext.CGContext;
    CGContextSaveGState(dc);
    CGContextTranslateCTM(dc, 0, self.bounds.size.height);
    CGContextScaleCTM(dc, 1, -1);
    CGContextDrawImage(dc, self.bounds, image);
    CGContextRestoreGState(dc);
    CGImageRelease(image);
}

- (NSRect)frameSelection { return _selection; }

/* Keep the original crop size even when the encoder scaled down the movie.
 * While paused the user can move the guide without reconfiguring the stream. */
- (NSRect)selectedRegion {
    return NSMakeRect(NSMinX(_selection), NSMaxY(_selection) - NSHeight(_region),
                      NSWidth(_region), NSHeight(_region));
}

- (NSRect)guideRegion {
    return _bar.phase == SNIP_REC_PAUSED ? [self selectedRegion] : _region;
}

/* A drag can end outside the panel or be interrupted by a modal window. */
- (void)panChanged {
    if (!_prefs.rec_border && _bar.phase != SNIP_REC_IDLE) [self updateFrame];
}

- (BOOL)wantsPan:(NSEventModifierFlags)flags {
    BOOL option = (flags & NSEventModifierFlagOption) != 0;
    return (_bar.phase == SNIP_REC_IDLE) != option;
}

/* Nonactivating windows don't get flagsChanged: in another app. Poll just the
 * modifier from the recorder's timer. Never intercept an existing drag. */
- (void)checkPan {
    BOOL wanted = [self wantsPan:NSEvent.modifierFlags];
    if (!wanted && !_pan.visible) return;
    SnipRecordEdge *view = (SnipRecordEdge *)_pan.contentView;
    BOOL enabled = _bar.phase != SNIP_REC_PREPARING && _bar.phase != SNIP_REC_FINALIZING && !snip_core_is_capturing() && !NSApp.modalWindow;
    NSUInteger buttons = NSEvent.pressedMouseButtons;
    if (enabled && _pan.visible) {
        if (view->_drag && ((buttons & 1) || queued_button(_pan, NSEventMaskLeftMouseUp))) return;
        if (!view->_drag && (!wanted || (buttons & 1)) && queued_button(_pan, NSEventMaskLeftMouseDown)) return;
    }
    if (view->_drag) {
        view->_drag = 0;
        [self panChanged];
    }
    NSPoint p = NSEvent.mouseLocation;
    NSRect region = [self guideRegion];
    BOOL inside = enabled && wanted && !buttons && NSPointInRect(p, region);
    if (inside) {
        NSInteger top = [NSWindow windowNumberAtPoint:p belowWindowWithWindowNumber:0];
        if (top == _pan.windowNumber)
            top = [NSWindow windowNumberAtPoint:p belowWindowWithWindowNumber:top];
        NSWindow *own = [NSApp windowWithWindowNumber:top];
        inside = !own || own == _popup;
    }
    if (inside) {
        /* Bound the backing surface even for full-size Retina recordings. */
        if (!_pan.visible || !NSContainsRect(region, _pan.frame) || !NSPointInRect(p, NSInsetRect(_pan.frame, 16, 16))) {
            [_pan setFrame:NSIntersectionRect(region, NSMakeRect(p.x - 96, p.y - 96, 192, 192)) display:YES];
            [_pan orderFrontRegardless];
        }
        if (_bar.phase == SNIP_REC_COUNTDOWN) _popup.ignoresMouseEvents = YES;
        [NSCursor.openHandCursor set];
    } else if (_pan.visible) {
        [_pan orderOut:nil];
        if (_bar.phase == SNIP_REC_COUNTDOWN) _popup.ignoresMouseEvents = NO;
        if (!snip_core_is_capturing() && !NSApp.modalWindow &&
            (!wanted || !NSPointInRect(p, region) || _bar.phase == SNIP_REC_PREPARING || _bar.phase == SNIP_REC_FINALIZING)) [NSCursor.arrowCursor set];
    }
}

- (CGRect)sourceRect:(NSRect)region {
    return CGRectMake(NSMinX(region) - NSMinX(_screenFrame), NSMaxY(_screenFrame) - NSMaxY(region),
                      NSWidth(region), NSHeight(region));
}

- (void)updateSource {
    if (!_bar.live || _bar.phase == SNIP_REC_FINALIZING || _updating || CMTIME_IS_VALID(_awaited)) return;
    if (_bar.phase == SNIP_REC_PAUSED && !_resumeRequested) return;
    NSRect r = [self selectedRegion];
    BOOL move = !NSEqualRects(r, _region);
    BOOL cursor = _config.showsCursor;
    if (!move && cursor == _bar.cursor) {
        /* A previous live move can still be in flight when Pause is pressed.
         * Resume only after the last requested crop has been acknowledged. */
        if (_resumeRequested) {
            _resumeRequested = NO;
            [self setStreamPaused:NO];
        }
        return;
    }
    _updating = YES;
    _config.sourceRect = [self sourceRect:r];
    _config.showsCursor = _bar.cursor;
    if (@available(macOS 15.0, *)) _config.showMouseClicks = _bar.clicks && _bar.cursor;
    if (move) dispatch_async(_queue, ^{ self->_after = kCMTimePositiveInfinity; });
    [_stream updateConfiguration:_config completionHandler:^(NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self != g_recording || self->_bar.phase == SNIP_REC_FINALIZING) return;
            self->_updating = NO;
            if (error) {
                NSBeep();
                if (move) return [self finish:NO];
                self->_config.showsCursor = self->_bar.cursor = cursor;
                self.needsDisplay = YES;
            } else if (move) {
                self->_region = r;
                self->_moved = YES;
                [self updateFrame];
                [self positionBar];
                [self resumeVideo];
            }
            [self updateSource];
        });
    }];
}

- (void)dragFrame:(int)edges selection:(NSRect)r dx:(CGFloat)dx dy:(CGFloat)dy {
    if (_bar.phase == SNIP_REC_PAUSED && _bar.pending) return;
    if (_bar.phase == SNIP_REC_PREPARING || _bar.phase == SNIP_REC_FINALIZING || snip_core_is_capturing() || NSApp.modalWindow) return;
    // AppKit uses points from the bottom left. Convert only at the boundary.
    NSRect m = _screenFrame;
    CGRect src = [self sourceRect:r];
    snip_rect_t initial = { (int)lround(CGRectGetMinX(src) * _scale), (int)lround(CGRectGetMinY(src) * _scale),
                            (int)lround(CGRectGetMaxX(src) * _scale), (int)lround(CGRectGetMaxY(src) * _scale) };
    snip_rect_t screen = { 0, 0, (int)lround(NSWidth(m) * _scale), (int)lround(NSHeight(m) * _scale) };
    int sides = (edges & (EdgeLeft | EdgeRight)) | ((edges & EdgeTop) >> 2) | ((edges & EdgeBottom) << 2);
    snip_rect_t next = snip_core_record_drag(&_bar, initial, screen, sides, (int)lround(dx * _scale), (int)lround(-dy * _scale));
    NSRect selection = NSMakeRect(NSMinX(m) + next.left / _scale, NSMaxY(m) - next.bottom / _scale,
                                  (next.right - next.left) / _scale, (next.bottom - next.top) / _scale);
    if (NSEqualRects(selection, _selection)) return;
    _selection = selection;
    if (_bar.live && _bar.phase != SNIP_REC_PAUSED) return [self updateSource];
    [self updateFrame];
    if (_bar.phase == SNIP_REC_COUNTDOWN) [self updatePopup];
    else [self positionBar];
}

- (void)updateFrame {
    SnipRecordEdge *pan = (SnipRecordEdge *)_pan.contentView;
    int style = snip_core_record_guide(&_bar, _prefs.rec_border, pan && pan->_drag != 0);
    BOOL edit = style == SNIP_GUIDE_EDITABLE;
    if (edit || _bar.phase == SNIP_REC_COUNTDOWN) {
        snip_size_t size = snip_core_record_dimensions((int)lround(NSWidth(_selection) * _scale),
                                                       (int)lround(NSHeight(_selection) * _scale), _bar.format == REC_FORMAT_GIF);
        _bar.width = size.width;
        _bar.height = size.height;
        _region = NSMakeRect(NSMinX(_selection), NSMaxY(_selection) - _bar.height / _scale,
                             _bar.width / _scale, _bar.height / _scale);
    }
    CGFloat t = edit ? 6 : 3;
    NSRect region = [self guideRegion];
    CGFloat x = NSMinX(region), y = NSMinY(region), w = NSWidth(region), h = NSHeight(region);
    NSRect edges[] = {
        NSMakeRect(x - t, y, t, h), NSMakeRect(x - t, y - t, w + 2 * t, t),
        NSMakeRect(x + w, y, t, h), NSMakeRect(x - t, y + h, w + 2 * t, t)
    };
    for (int i = 0; i < 4; ++i) {
        NSPanel *p = _guide[i];
        if (style == SNIP_GUIDE_HIDDEN) {
            [p orderOut:nil];
            continue;
        }
        SnipRecordEdge *v = (SnipRecordEdge *)p.contentView;
        v->_guideStyle = style;
        p.ignoresMouseEvents = !edit;
        [p setFrame:edges[i] display:YES];
        [p invalidateCursorRectsForView:v];
        v.needsDisplay = YES;
        [p orderFrontRegardless];
    }
}

- (void)setBorderVisible:(BOOL)visible {
    if (_prefs.rec_border == visible || _bar.phase == SNIP_REC_FINALIZING) return;
    _prefs.rec_border = visible;
    if (_bar.live || _bar.phase == SNIP_REC_COUNTDOWN || _bar.phase == SNIP_REC_PREPARING) [self updateFrame];
}

- (void)skipCountdown:(id)sender {
    (void)sender;
    if (_bar.phase == SNIP_REC_COUNTDOWN) [self performAction:SNIP_REC_START];
}

- (void)updatePopup {
    if (!_prefs.rec_toolbar && (_bar.live || _bar.phase == SNIP_REC_PREPARING)) {
        [_popup orderOut:nil];
        return;
    }
    int32_t cx = 0;
    BOOL cd = _bar.phase == SNIP_REC_COUNTDOWN;
    bool hasShortcut = _bar.hover == SNIP_REC_PAUSE
        ? !cd && macos_pause_shortcut && macos_pause_shortcut(true)
        : NSApp.active && _panel.keyWindow && self.acceptsFirstResponder;
    const char *hint = cd ? NULL : snip_core_record_hint(&_bar, _scale, hasShortcut, &cx);
    if (!cd && !hint) {
        [_popup orderOut:nil];
        return;
    }
    NSButton *label = (NSButton *)_popup.contentView;
    BOOL dark = snip_core_is_dark_theme();
    _popup.appearance = [NSAppearance appearanceNamed:dark ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua];
    /* Button tint does not reliably color a borderless button's title. */
    NSString *text = cd ? [NSString stringWithFormat:@"%d", _bar.clock.remaining] : [NSString stringWithUTF8String:hint];
    label.attributedTitle = [[NSAttributedString alloc] initWithString:text attributes:@{
        NSFontAttributeName: cd ? [NSFont boldSystemFontOfSize:46] : [NSFont systemFontOfSize:12],
        NSForegroundColorAttributeName: [NSColor colorWithWhite:dark ? 0.94 : 0.12 alpha:1]
    }];
    _popup.ignoresMouseEvents = !cd || _pan.visible;
    _popup.alphaValue = cd ? 232.0 / 255.0 : 1;
    _popup.backgroundColor = [NSColor colorWithWhite:dark ? 0.17 : 1 alpha:1];
    label.layer.borderColor = cd ? accent().CGColor : [NSColor colorWithWhite:dark ? 0.35 : 0.55 alpha:1].CGColor;
    label.layer.borderWidth = cd ? 2 : 1 / _scale;
    NSRect r;
    if (cd) {
        r = NSMakeRect(NSMidX(_region) - 46, NSMidY(_region) - 46, 92, 92);
    } else {
        NSRect bar = _panel.frame, work = (_panel.screen ?: _screen).visibleFrame;
        CGFloat width = ceil(label.attributedTitle.size.width) + 14;
        CGFloat x = NSMinX(bar) + cx / _scale - width / 2;
        CGFloat y = NSMinY(bar) - 28;
        if (y < NSMinY(work) + 4) y = NSMaxY(bar) + 4;
        r = NSMakeRect(fmax(NSMinX(work) + 4, fmin(x, NSMaxX(work) - width - 4)), y, width, 24);
    }
    [_popup setFrame:r display:YES];
    [_popup orderFrontRegardless];
}


- (void)positionBar {
    snip_size_t size = snip_core_record_size(&_bar, _scale);
    CGFloat w = size.width / _scale, h = size.height / _scale;
    NSRect work = _screen.visibleFrame;
    NSRect region = [self guideRegion];
    CGFloat x = NSMaxX(region) - w;
    CGFloat gap = _bar.live ? 9 : 12;
    CGFloat y = NSMinY(region) - h - gap;
    if (y < NSMinY(work)) y = NSMaxY(region) + gap;
    if (y + h > NSMaxY(work)) {
        x = NSMaxX(work) - w - 14;
        y = NSMinY(work) + 14;
    }
    if (self.placed) {
        work = (_panel.screen ?: _screen).visibleFrame;
        x = NSMinX(_panel.frame);
        y = NSMaxY(_panel.frame) - h;
    }
    x = fmax(NSMinX(work) + 4, fmin(x, NSMaxX(work) - w - 4));
    y = fmax(NSMinY(work) + 4, fmin(y, NSMaxY(work) - h - 4));
    [_panel setFrame:NSMakeRect(x, y, w, h) display:YES];
    self.needsDisplay = YES;
}

- (void)present:(NSScreen *)screen region:(snip_rect_t)region gif:(BOOL)gif {
    _screen = screen;
    _screenFrame = screen.frame;
    _scale = fmax(1, screen.backingScaleFactor);
    _prefs = snip_core_settings();
    /* Another screenshot can change the foreground app and the save folder. */
    _folder = [NSString stringWithUTF8String:snip_core_output_dir(true)];
    _stem = macos_capture_stem();
    snip_core_record_init(&_bar, gif);
    _bar.width = region.right - region.left;
    _bar.height = region.bottom - region.top;
    _selection = NSMakeRect(NSMinX(screen.frame) + region.left / _scale,
                         NSMaxY(screen.frame) - region.bottom / _scale,
                         _bar.width / _scale, _bar.height / _scale);
    _queue = dispatch_queue_create("sniplite.record", DISPATCH_QUEUE_SERIAL);
    NSWindowStyleMask style = NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel;
    for (int i = 0; i < 4; ++i) {
        NSPanel *p = auxiliary_panel(NSFloatingWindowLevel);
        SnipRecordEdge *edge = [[SnipRecordEdge alloc] initWithFrame:p.contentView.bounds];
        edge->_owner = self;
        edge->_side = 1 << i;
        p.contentView = edge;
        _guide[i] = p;
    }
    _popup = auxiliary_panel(NSFloatingWindowLevel + 2);
    _pan = auxiliary_panel(NSFloatingWindowLevel);
    _pan.opaque = NO;
    _pan.backgroundColor = [NSColor colorWithWhite:0 alpha:1.0 / 255];
    SnipRecordEdge *move = [[SnipRecordEdge alloc] initWithFrame:_pan.contentView.bounds];
    move->_owner = self;
    move->_side = EdgeMove;
    _pan.contentView = move;
    NSButton *label = [NSButton buttonWithTitle:@"" target:self action:@selector(skipCountdown:)];
    label.bordered = NO;
    label.wantsLayer = YES;
    label.focusRingType = NSFocusRingTypeNone;
    _popup.contentView = label;
    [self updateFrame];

    _panel = [[SnipRecordPanel alloc] initWithContentRect:NSMakeRect(0, 0, 1, 1)
                                               styleMask:style backing:NSBackingStoreBuffered defer:NO];
    _panel.level = NSFloatingWindowLevel + 1;
    _panel.hidesOnDeactivate = NO;
    _panel.collectionBehavior = NSWindowCollectionBehaviorFullScreenAuxiliary;
    _panel.contentView = self;
    _panel.acceptsMouseMovedEvents = YES;
    [self positionBar];
    [_panel makeFirstResponder:self];
    if (NSApp.active) [_panel makeKeyAndOrderFront:nil];
    else [_panel orderFrontRegardless];
    _timer = [NSTimer scheduledTimerWithTimeInterval:0.032 target:self selector:@selector(tick:) userInfo:nil repeats:YES];
}

- (int)controlAt:(NSPoint)p {
    if (!NSPointInRect(p, self.bounds)) return 0;
    return snip_core_record_bar(&_bar, _scale, (int)(p.x * _scale), (int)(p.y * _scale), NULL);
}

- (int)recordPointer:(snip_pointer_kind_t)kind hit:(int)hit {
    snip_record_pointer_t result = snip_core_record_pointer(&_bar, kind, hit);
    if (result.hint) [self updatePopup];
    if (result.redraw) self.needsDisplay = YES;
    return result.action;
}

- (NSCursor *)barCursorAt:(NSPoint)p {
    int hit = [self controlAt:p];
    [self recordPointer:SNIP_POINTER_MOVE hit:hit];
    return hit ? NSCursor.arrowCursor : NSCursor.openHandCursor;
}

- (void)mouseDown:(NSEvent *)event {
    int hit = [self controlAt:[self convertPoint:event.locationInWindow fromView:nil]];
    if ([self beginBarDrag:event background:!hit]) hit = 0;
    [self recordPointer:SNIP_POINTER_DOWN hit:hit];
}

- (void)mouseUp:(NSEvent *)event {
    if ([self endBarDrag:event]) return;
    int hit = [self controlAt:[self convertPoint:event.locationInWindow fromView:nil]];
    int action = [self recordPointer:SNIP_POINTER_UP hit:hit];
    if (action) [self performAction:action];
}

- (void)closeInput {
    _closed = YES;
    [_mic stopRunning];
    _mic = nil;
}

- (void)cleanup {
    [_timer invalidate];
    _timer = nil;
    if (_noticesPaused && !_stream) dispatch_async(_queue, ^{ [self closeInput]; });
    if (_noticesPaused) macos_pause_notices(NO);
    for (int i = 0; i < 4; ++i) [_guide[i] close];
    [_pan close];
    [_popup close];
    [_panel close];
    _panel.contentView = nil;
    _panel = nil;
    _stream = nil;
    if (_quitting) dispatch_async(dispatch_get_main_queue(), ^{ [NSApp replyToApplicationShouldTerminate:YES]; });
    g_recording = nil;
}

/* NSFileManager refuses replacement. Retry only name collisions and keep
 * the completed temporary movie if the chosen folder becomes unavailable. */
- (void)saveRecording:(BOOL)ok {
    if (_noticesPaused) {
        macos_pause_notices(NO);
        _noticesPaused = NO;
    }
    for (int i = 0; i < 4; ++i) [_guide[i] orderOut:nil];
    [_popup orderOut:nil];
    [_panel orderOut:nil];
    NSFileManager *files = NSFileManager.defaultManager;
    NSError *error = nil;
    NSString *title = nil, *detail = nil;
    BOOL keep = NO;
    if (ok && !_discard) {
        keep = YES;
        char suffix[5];
        for (unsigned i = 0; _folder.length && snip_core_file_suffix(i, suffix); ++i) {
            NSString *name = i ? [_stem stringByAppendingFormat:@"%s", suffix] : _stem;
            NSString *path = [_folder stringByAppendingPathComponent:[name stringByAppendingPathExtension:_file.pathExtension]];
            if ([files moveItemAtURL:_file toURL:[NSURL fileURLWithPath:path] error:&error]) {
                keep = NO;
                error = nil;
                char buf[256];
                NSString *summary = [NSString stringWithUTF8String:snip_core_record_notice(
                    buf, false, _bar.audio, _bar.missing_audio, _bar.audio_lost ? _bar.missing_audio : 0)];
                if (_quitting && _bar.missing_audio) {
                    // A transient notice disappears as soon as we reply to AppKit.
                    title = summary;
                    detail = path;
                } else macos_notice([NSString stringWithFormat:@"%@   %@", summary, path]);
                break;
            }
            if (![error.domain isEqualToString:NSCocoaErrorDomain] || error.code != NSFileWriteFileExistsError) break;
        }
        if (keep) {
            // A missing destination and a missing source can produce the same move error.
            NSError *sourceError = nil;
            [files attributesOfItemAtPath:_file.path error:&sourceError];
            if ([sourceError.domain isEqualToString:NSCocoaErrorDomain] &&
                (sourceError.code == NSFileNoSuchFileError || sourceError.code == NSFileReadNoSuchFileError))
                keep = NO;
            title = macos_label(keep ? "Save failed. Temporary file retained" : "Recording failed");
            detail = macos_label("Check screen recording access and available space.");
        }
    } else {
        // Only discard on request or after confirming that no frames were written.
        if (!_discard) {
            title = macos_label("Recording failed");
            detail = _writer.error.localizedDescription ?: macos_label("Check screen recording access and available space.");
        }
        if (_file) {
            NSDictionary *attrs = _discard ? nil : [files attributesOfItemAtPath:_file.path error:&error];
            BOOL remove = _discard || (attrs && !attrs.fileSize);
            keep = !remove || ![files removeItemAtURL:_file error:&error];
            if (keep && [error.domain isEqualToString:NSCocoaErrorDomain] &&
                (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError)) {
                keep = NO;
                error = nil;
            }
            if (keep && remove) title = macos_label("Could not delete temporary file");
        }
    }
    if (title) {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = title;
        NSString *reason = error.localizedDescription ?: detail;
        alert.informativeText = keep ? [NSString stringWithFormat:@"%@\n%@", reason ?: title, _file.path] : reason;
        macos_run_dialog(alert);
    }
    [self cleanup];
}

- (void)dealloc {
    free(_mix);
    if (_mixFormat) CFRelease(_mixFormat);
}

- (BOOL)prepareWriter {
    NSString *extension = [NSString stringWithUTF8String:snip_core_record_extension(&_bar)];
    NSString *name = [NSUUID.UUID.UUIDString stringByAppendingPathExtension:extension];
    _file = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:name]];
    _last = kCMTimeInvalid;
    _cut = kCMTimeZero;
    if (_gif) {
        if (!snip_core_rec_begin(_bar.width, _bar.height, _bar.fps)) return NO;
        _gifFile = fopen(_file.fileSystemRepresentation, "wbx");
        if (!_gifFile) snip_core_rec_cancel();
        return _gifFile != NULL;
    }

    _writer = [AVAssetWriter assetWriterWithURL:_file fileType:AVFileTypeMPEG4 error:nil];
    if (!_writer) return NO;
    uint32_t bitrate = snip_core_record_bitrate(&_bar);
    NSDictionary *settings = @{
        AVVideoCodecKey: AVVideoCodecTypeH264, AVVideoWidthKey: @(_bar.width), AVVideoHeightKey: @(_bar.height),
        AVVideoCompressionPropertiesKey: @{
            AVVideoAverageBitRateKey: @((int)bitrate), AVVideoExpectedSourceFrameRateKey: @(_bar.fps),
            AVVideoMaxKeyFrameIntervalKey: @(_bar.fps * 2)
        }
    };
    _video = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:settings];
    _video.expectsMediaDataInRealTime = YES;
    if (![_writer canAddInput:_video]) return NO;
    [_writer addInput:_video];
    _adaptor = [AVAssetWriterInputPixelBufferAdaptor assetWriterInputPixelBufferAdaptorWithAssetWriterInput:_video
                                                                             sourcePixelBufferAttributes:nil];
    if (_bar.audio) {
        if (_bar.audio == 3) {
            AudioStreamBasicDescription pcm = {
                .mSampleRate = AudioRate, .mFormatID = kAudioFormatLinearPCM,
                .mFormatFlags = kAudioFormatFlagsNativeFloatPacked,
                .mChannelsPerFrame = 2, .mBitsPerChannel = 32, .mBytesPerFrame = 8,
                .mFramesPerPacket = 1, .mBytesPerPacket = 8
            };
            _mix = calloc(1, sizeof(*_mix));
            if (!_mix || CMAudioFormatDescriptionCreate(NULL, &pcm, 0, NULL, 0, NULL, NULL, &_mixFormat)) return NO;
        }
        NSDictionary *audio = @{ AVFormatIDKey: @(kAudioFormatMPEG4AAC), AVSampleRateKey: @(AudioRate),
                                 AVNumberOfChannelsKey: @2, AVEncoderBitRateKey: @128000 };
        _audio = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio outputSettings:audio];
        _audio.expectsMediaDataInRealTime = YES;
        if (![_writer canAddInput:_audio]) return NO;
        [_writer addInput:_audio];
    }
    return [_writer startWriting];
}

- (BOOL)flushGIF:(CMTime)end final:(BOOL)final {
    return snip_core_rec_flush_at(_gifFile, CMTimeGetSeconds(end) * 1000, final);
}

/* Dropping muted samples shortens the AAC track. Give the encoder silent
 * PCM of the same shape, without modifying ScreenCaptureKit's buffers. */
- (CMSampleBufferRef)copyAudio:(CMSampleBufferRef)sample timing:(CMSampleTimingInfo)timing CF_RETURNS_RETAINED {
    CMSampleBufferRef result = NULL;
    if (!_muted) {
        CMSampleBufferCreateCopyWithNewTiming(NULL, sample, 1, &timing, &result);
        return result;
    }
    CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sample);
    size_t bytes = block ? CMBlockBufferGetDataLength(block) : 0;
    if (!bytes) return NULL;
    if (!_silence || CMBlockBufferGetDataLength(_silence) != bytes) {
        if (_silence) CFRelease(_silence);
        _silence = NULL;
        if (CMBlockBufferCreateWithMemoryBlock(NULL, NULL, bytes, NULL, NULL, 0, bytes, 0, &_silence) != noErr ||
            CMBlockBufferFillDataBytes(0, _silence, 0, bytes) != noErr) return NULL;
    }
    size_t size = CMSampleBufferGetSampleSize(sample, 0);
    CMSampleBufferCreateReady(NULL, _silence, CMSampleBufferGetFormatDescription(sample),
        CMSampleBufferGetNumSamples(sample), 1, &timing, size ? 1 : 0, size ? &size : NULL, &result);
    return result;
}

/* A single AAC track plays both sources even in players that select only
 * the first audio track. Emit in timestamp order regardless of callback order. */
- (BOOL)flushMix:(int64_t)until {
    AudioMix *m = _mix;
    if (until <= m->head) return YES;
    size_t frameBytes = sizeof(m->frames[0]);
    size_t count = until - m->head;
    size_t index = m->head & (MixFrames - 1);
    size_t first = MIN(count, MixFrames - index);
    CMBlockBufferRef block = NULL;
    if (count > MixFrames || CMBlockBufferCreateWithMemoryBlock(NULL, NULL, count * frameBytes, NULL,
        NULL, 0, count * frameBytes, kCMBlockBufferAssureMemoryNowFlag, &block)) return NO;
    CMSampleTimingInfo timing = {CMTimeMake(1, AudioRate), CMTimeMake(m->head, AudioRate), kCMTimeInvalid};
    CMSampleBufferRef sample = NULL;
    char *bytes = NULL;
    if (!CMBlockBufferGetDataPointer(block, 0, NULL, NULL, &bytes)) {
        memcpy(bytes, m->frames[index], first * frameBytes);
        memcpy(bytes + first * frameBytes, m->frames, (count - first) * frameBytes);
    }
    BOOL ok = bytes && !CMSampleBufferCreateReady(NULL, block, _mixFormat, count, 1, &timing, 1, &frameBytes, &sample) &&
        [_audio appendSampleBuffer:sample];
    if (sample) CFRelease(sample);
    CFRelease(block);
    memset(m->frames[index], 0, first * frameBytes);
    memset(m->frames, 0, (count - first) * frameBytes);
    m->head = until;
    return ok;
}

/* Trim overlapping packets after a pause. A missing source must never hold
 * the other one back indefinitely or make the buffer grow. */
- (BOOL)mixAudio:(CMSampleBufferRef)sample at:(CMTime)time mic:(BOOL)mic {
    AudioMix *m = _mix;
    int64_t start = CMTimeConvertScale(time, AudioRate, kCMTimeRoundingMethod_Default).value;
    CMItemCount count = CMSampleBufferGetNumSamples(sample);
    if (count <= 0 || count > MixFrames || start > INT64_MAX - count) return NO;
    int64_t end = start + count;
    if (end <= MAX(m->head, m->end[mic])) return YES;
    if (end - m->head > MixFrames) {
        if (!_audio.readyForMoreMediaData) return YES;
        if (![self flushMix:MAX(m->end[0], m->end[1])]) return NO;
        m->head = MAX(m->head, start);
    }
    if (!_muted) {
        const AudioStreamBasicDescription *pcm = CMAudioFormatDescriptionGetStreamBasicDescription(
            CMSampleBufferGetFormatDescription(sample));
        if (!pcm || pcm->mFormatID != kAudioFormatLinearPCM || pcm->mSampleRate != AudioRate ||
            !(pcm->mFormatFlags & kAudioFormatFlagIsFloat) || pcm->mBitsPerChannel != 32) return NO;
        /* ScreenCaptureKit sends planar PCM, AVCapture sends interleaved
         * PCM. Read contiguous blocks in place, copying only fragmented data. */
        CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sample);
        unsigned channels = pcm->mChannelsPerFrame;
        unsigned stride = (pcm->mFormatFlags & kAudioFormatFlagIsNonInterleaved) ? 1 : channels;
        if (!block || !channels || channels > 2 || pcm->mBytesPerFrame != stride * sizeof(float)) return NO;
        size_t bytes = (size_t)count * channels * sizeof(float), contiguous = 0, total = 0;
        char *data = NULL;
        void *copy = NULL;
        if (CMBlockBufferGetDataPointer(block, 0, &contiguous, &total, &data) || total != bytes) return NO;
        if (contiguous != bytes) {
            copy = malloc(bytes);
            if (!copy || CMBlockBufferCopyDataBytes(block, 0, bytes, copy)) {
                free(copy);
                return NO;
            }
            data = copy;
        }
        const float *l = (const float *)data;
        const float *r = channels == 1 ? l : l + (stride == 1 ? count : 1);
        for (int64_t i = MAX(start, MAX(m->head, m->end[mic])); i < end; ++i) {
            float *out = m->frames[i & (MixFrames - 1)];
            size_t j = (i - start) * stride;
            out[0] += l[j] * 0.5f;
            out[1] += r[j] * 0.5f;
        }
        free(copy);
    }
    m->end[mic] = end;
    int64_t ready = MAX(MIN(m->end[0], m->end[1]), MAX(m->end[0], m->end[1]) - MixLead);
    return ready - m->head < 1024 || !_audio.readyForMoreMediaData || [self flushMix:ready];
}

/* All samples use the host timebase. Removing the same pause interval from
 * both tracks avoids stretching video or drifting away from the audio. */
- (void)writeAudio:(CMSampleBufferRef)sample mic:(BOOL)mic {
    if (_closed || _paused || _failed || !CMTIME_IS_VALID(_origin) || !_audio || !CMSampleBufferDataIsReady(sample)) return;
    CMSampleTimingInfo timing;
    if (CMSampleBufferGetSampleTimingInfo(sample, 0, &timing) != noErr) return;
    CMTime pts = timing.presentationTimeStamp;
    CMClockRef clock = mic ? _mic.synchronizationClock : NULL;
    if (clock) pts = CMSyncConvertTime(pts, clock, CMClockGetHostTimeClock());
    if (!CMTIME_IS_NUMERIC(pts)) return;
    timing.presentationTimeStamp = CMTimeSubtract(CMTimeSubtract(pts, _origin), _cut);
    if (_mix) {
        _failed = ![self mixAudio:sample at:timing.presentationTimeStamp mic:mic];
    } else {
        if (!_audio.readyForMoreMediaData || CMTimeCompare(timing.presentationTimeStamp, kCMTimeZero) < 0) return;
        timing.decodeTimeStamp = kCMTimeInvalid;
        CMSampleBufferRef retimed = [self copyAudio:sample timing:timing];
        _failed = !retimed || ![_audio appendSampleBuffer:retimed];
        if (retimed) CFRelease(retimed);
    }
    if (_failed) dispatch_async(dispatch_get_main_queue(), ^{ [self finish:NO]; });
}

- (void)captureOutput:(AVCaptureOutput *)output didOutputSampleBuffer:(CMSampleBufferRef)sample
       fromConnection:(AVCaptureConnection *)connection {
    (void)output;
    (void)connection;
    [self writeAudio:sample mic:YES];
}

- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sample ofType:(SCStreamOutputType)type {
    (void)stream;
    if (type == SCStreamOutputTypeAudio) return [self writeAudio:sample mic:NO];
    if (_closed || _paused || _failed || !CMSampleBufferDataIsReady(sample)) return;
    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sample);
    if (!CMTIME_IS_NUMERIC(pts) || (CMTIME_IS_VALID(_after) && CMTimeCompare(pts, _after) < 0)) return;
    CFArrayRef info = CMSampleBufferGetSampleAttachmentsArray(sample, false);
    if (info && CFArrayGetCount(info)) {
        NSDictionary *item = (__bridge NSDictionary *)CFArrayGetValueAtIndex(info, 0);
        NSInteger status = [item[SCStreamFrameInfoStatus] integerValue];
        if (status != SCFrameStatusComplete && status != SCFrameStatusStarted) return;
    }
    [self writeFrame:CMSampleBufferGetImageBuffer(sample) at:pts];
}

- (void)writeFrame:(CVPixelBufferRef)frame at:(CMTime)pts {
    if (!frame || CVPixelBufferGetWidth(frame) != (size_t)_bar.width ||
        CVPixelBufferGetHeight(frame) != (size_t)_bar.height) return;
    OSType format = CVPixelBufferGetPixelFormatType(frame);
    if (format != kCVPixelFormatType_32BGRA && (_gif || format != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)) return;
    if (!CMTIME_IS_VALID(_origin)) {
        _origin = pts;
        _cut = kCMTimeZero;
        if (!_gif) [_writer startSessionAtSourceTime:kCMTimeZero];
    }
    CMTime time = CMTimeSubtract(CMTimeSubtract(pts, _origin), _cut);
    BOOL first = !CMTIME_IS_VALID(_last);
    if (!first && CMTimeCompare(time, _last) <= 0) return;
    if (_gif) {
        if (CVPixelBufferLockBaseAddress(frame, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) return;
        BOOL compare = _tail && CVPixelBufferLockBaseAddress(_tail, kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess;
        if ((!first && ![self flushGIF:time final:NO]) ||
            !snip_core_rec_delta(CVPixelBufferGetBaseAddress(frame), (int32_t)(CVPixelBufferGetBytesPerRow(frame) / 4),
                                 compare ? CVPixelBufferGetBaseAddress(_tail) : NULL,
                                 compare ? (int32_t)(CVPixelBufferGetBytesPerRow(_tail) / 4) : 0)) _failed = YES;
        if (compare) CVPixelBufferUnlockBaseAddress(_tail, kCVPixelBufferLock_ReadOnly);
        if (_tail) CVPixelBufferRelease(_tail);
        _tail = CVPixelBufferRetain(frame);
        CVPixelBufferUnlockBaseAddress(frame, kCVPixelBufferLock_ReadOnly);
    } else {
        /* A stationary desktop may never send another complete frame. Keep
         * only the newest change while the encoder is full, at its own PTS. */
        _pending = !_video.readyForMoreMediaData;
        if (_tail) CVPixelBufferRelease(_tail);
        _tail = _pending || _audio ? CVPixelBufferRetain(frame) : NULL;
        if (!_pending && ![_adaptor appendPixelBuffer:frame withPresentationTime:time]) _failed = YES;
    }
    _last = time;
    if (first && !_failed) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self != g_recording || self->_bar.phase != SNIP_REC_PREPARING) return;
            self->_firstFrameMs = (uint64_t)(CACurrentMediaTime() * 1000);
            if (!self->_streamPending) [self showRecording];
        });
    }
    /* Give each confirmed position a frame before requesting another one.
     * Otherwise continuous drag events can starve the encoder indefinitely. */
    if (CMTIME_IS_VALID(_after) && !_failed) {
        CMTime from = _after;
        _after = kCMTimeInvalid;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self == g_recording && !CMTimeCompare(self->_awaited, from)) {
                self->_awaited = kCMTimeInvalid;
                [self updateSource];
            }
        });
    }
    if (_failed) dispatch_async(dispatch_get_main_queue(), ^{ [self finish:NO]; });
}

/* An idle desktop may deliver the only changed frame before the new crop is
 * acknowledged, or while paused. Request one fresh frame only if the stream
 * didn't supply one. A newer crop, pause or stop invalidates the request. */
- (void)resumeVideo {
    if (_bar.phase == SNIP_REC_PAUSED || !_moved) return;
    CMTime from = _awaited = host_time();
    CGRect rect = _config.sourceRect;
    OSType format = _config.pixelFormat;
    BOOL cursor = _config.showsCursor;
    dispatch_async(_queue, ^{ self->_after = from; });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 8), _queue, ^{
        if (self->_closed || self->_paused || self->_failed || CMTimeCompare(self->_after, from)) return;
        SCStreamConfiguration *cfg = [[SCStreamConfiguration alloc] init];
        cfg.sourceRect = rect;
        cfg.width = self->_bar.width;
        cfg.height = self->_bar.height;
        cfg.pixelFormat = format;
        cfg.showsCursor = cursor;
        [SCScreenshotManager captureSampleBufferWithFilter:self->_filter configuration:cfg
            completionHandler:^(CMSampleBufferRef sample, NSError *error) {
                CVPixelBufferRef frame = error || !sample ? NULL : CMSampleBufferGetImageBuffer(sample);
                if (frame) CVPixelBufferRetain(frame);
                dispatch_async(self->_queue, ^{
                    if (!self->_closed && !self->_paused && !self->_failed && !CMTimeCompare(self->_after, from)) {
                        if (frame) [self writeFrame:frame at:from];
                        if (!CMTimeCompare(self->_after, from)) dispatch_async(dispatch_get_main_queue(), ^{
                            if (self == g_recording && !CMTimeCompare(self->_awaited, from)) [self finish:NO];
                        });
                    }
                    if (frame) CVPixelBufferRelease(frame);
                });
            }];
    });
}

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
    (void)stream;
    (void)error;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_bar.phase != SNIP_REC_FINALIZING && self == g_recording) [self finish:NO];
    });
}

- (void)missingAudio:(int)source {
    if (!snip_core_record_audio(&_bar, _bar.audio & ~source, _bar.live ? source : 0)) return;
    if (_bar.live) {
        _bar.hover = 0;
        [self updatePopup];
        [self positionBar];
    }
}

- (void)micStopped:(NSNotification *)notification {
    (void)notification;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self == g_recording && self->_bar.phase != SNIP_REC_FINALIZING && (self->_bar.audio & 2)) {
            [self missingAudio:2];
            dispatch_async(self->_queue, ^{ [self->_mic stopRunning]; });
        }
    });
}

/* AVCaptureSession also works on macOS 14. Configure and start the device
 * off the main thread and deliver both audio sources to the writer queue. */
- (BOOL)openMicrophone {
    AVCaptureDevice *device = [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeAudio];
    if (!device) return NO;
    AVCaptureDeviceInput *input = [AVCaptureDeviceInput deviceInputWithDevice:device error:nil];
    AVCaptureSession *session = [[AVCaptureSession alloc] init];
    if (!input || ![session canAddInput:input]) return NO;
    [session addInput:input];
    AVCaptureAudioDataOutput *output = [[AVCaptureAudioDataOutput alloc] init];
    if (![session canAddOutput:output]) return NO;
    [session addOutput:output];
    output.audioSettings = @{
        AVFormatIDKey: @(kAudioFormatLinearPCM), AVSampleRateKey: @(AudioRate), AVNumberOfChannelsKey: @2,
        AVLinearPCMBitDepthKey: @32, AVLinearPCMIsFloatKey: @YES, AVLinearPCMIsBigEndianKey: @NO,
        AVLinearPCMIsNonInterleaved: @NO
    };
    [output setSampleBufferDelegate:self queue:_queue];
    [session startRunning];
    if (!session.running) return NO;
    _mic = session;
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(micStopped:)
        name:AVCaptureSessionDidStopRunningNotification object:session];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(micStopped:)
        name:AVCaptureDeviceWasDisconnectedNotification object:device];
    return YES;
}

- (void)startStream:(SCShareableContent *)content {
    if (self != g_recording || _bar.phase == SNIP_REC_FINALIZING) return;
    NSNumber *screenID = _screen.deviceDescription[@"NSScreenNumber"];
    SCDisplay *target = nil;
    for (SCDisplay *display in content.displays) {
        if (display.displayID == screenID.unsignedIntValue) target = display;
    }
    if (!target) {
        [self saveRecording:NO];
        return;
    }
    NSMutableArray *exclude = [NSMutableArray array];
    BOOL panExcluded = NO;
    for (SCWindow *window in content.windows) {
        BOOL pan = window.windowID == _pan.windowNumber;
        panExcluded |= pan;
        BOOL controls = window.windowID == _panel.windowNumber || window.windowID == _popup.windowNumber;
        BOOL own = pan || (controls && !_prefs.rec_include_toolbar);
        for (int i = 0; !own && i < 4; ++i) own = window.windowID == _guide[i].windowNumber;
        if (own) [exclude addObject:window];
    }
    if (!panExcluded) _pan.backgroundColor = NSColor.clearColor;
    SCContentFilter *filter = _filter = [[SCContentFilter alloc] initWithDisplay:target excludingWindows:exclude];
    _gif = _bar.format == REC_FORMAT_GIF;
    double ratio = fmin(1.0, 4096.0 / MAX(_bar.width, _bar.height));
    int mask = _gif ? ~0 : ~1;
    _bar.width = MAX(2, (int)(_bar.width * ratio) & mask);
    _bar.height = MAX(2, (int)(_bar.height * ratio) & mask);
    _config = [[SCStreamConfiguration alloc] init];
    _config.sourceRect = [self sourceRect:_region];
    _config.width = _bar.width;
    _config.height = _bar.height;
    _config.minimumFrameInterval = CMTimeMake(1, _bar.fps);
    _config.queueDepth = 4;
    _config.pixelFormat = recording_format(_gif, _bar.clicks);
    if (_config.pixelFormat != kCVPixelFormatType_32BGRA)
        _config.colorMatrix = kCGDisplayStreamYCbCrMatrix_ITU_R_709_2;
    _config.showsCursor = _bar.cursor;
    if (@available(macOS 15.0, *)) _config.showMouseClicks = _bar.clicks && _bar.cursor;
    if (_bar.audio & 1) {
        _config.capturesAudio = YES;
        _config.sampleRate = AudioRate;
        _config.channelCount = 2;
        _config.excludesCurrentProcessAudio = YES;
    }
    /* A single-file development build has no purpose string. Accessing the
     * microphone without it would cause macOS to terminate the process. */
    if ((_bar.audio & 2) && [NSBundle.mainBundle objectForInfoDictionaryKey:@"NSMicrophoneUsageDescription"]) {
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL granted) {
            dispatch_async(self->_queue, ^{
                if (self->_closed) return;
                BOOL active = granted && [self openMicrophone];
                dispatch_async(dispatch_get_main_queue(), ^{ [self beginCapture:filter microphone:active]; });
            });
        }];
    } else [self beginCapture:filter microphone:NO];
}

- (void)beginCapture:(SCContentFilter *)filter microphone:(BOOL)active {
    if (self != g_recording || _bar.phase == SNIP_REC_FINALIZING) return;
    if (!active) [self missingAudio:2];
    _stream = [[SCStream alloc] initWithFilter:filter configuration:_config delegate:self];
    if ((_bar.audio & 1) && ![_stream addStreamOutput:self type:SCStreamOutputTypeAudio sampleHandlerQueue:_queue error:nil]) {
        [self missingAudio:1];
        _config.capturesAudio = NO;
        _stream = [[SCStream alloc] initWithFilter:filter configuration:_config delegate:self];
    }
    if (![_stream addStreamOutput:self type:SCStreamOutputTypeScreen sampleHandlerQueue:_queue error:nil] ||
        ![self prepareWriter]) {
        snip_core_record_finish(&_bar);
        dispatch_async(_queue, ^{ [self closeInput]; });
        [self saveRecording:NO];
        return;
    }
    _streamPending = YES;
    [_stream startCaptureWithCompletionHandler:^(NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self captureStarted:error]; });
    }];
}

- (void)captureStarted:(NSError *)error {
    if (self != g_recording) return;
    _streamPending = NO;
    if (_bar.phase == SNIP_REC_FINALIZING) return [self stopStream];
    if (error) return [self finish:NO];
    if (_firstFrameMs) [self showRecording];
}

// Stream startup and the first usable sample can arrive in either order.
// Only the main queue publishes the transition to the controls.
- (void)showRecording {
    if (!snip_core_record_started(&_bar, _firstFrameMs)) return;
    if (macos_pause_shortcut) macos_pause_shortcut(true);
    [self updatePopup];
    [self updateFrame];
    if (!stop_available) _prefs.rec_toolbar = true;
    if (!_prefs.rec_toolbar) return;
    if (_panel.keyWindow) [_panel orderOut:nil];
    [self positionBar];
    [_panel orderFrontRegardless];
}

- (void)ensureStopVisible {
    if (_prefs.rec_toolbar || !_bar.live || _bar.phase == SNIP_REC_FINALIZING) return;
    _prefs.rec_toolbar = true;
    [self positionBar];
    [_panel orderFrontRegardless];
}

- (void)tick:(NSTimer *)timer {
    (void)timer;
    [self checkPan];
    int tick = snip_core_record_tick(&_bar, (uint64_t)(CACurrentMediaTime() * 1000));
    if (tick == SNIP_TICK_IDLE) return;
    if (tick == SNIP_TICK_BEGIN) [self performAction:SNIP_REC_START];
    else if (_bar.phase == SNIP_REC_COUNTDOWN) [self updatePopup];
    else {
        if (tick == SNIP_TICK_MEASURE) {
            NSDictionary *attr = [NSFileManager.defaultManager attributesOfItemAtPath:_file.path error:nil];
            _bar.file_bytes = attr.fileSize;
        }
        self.needsDisplay = YES;
    }
}

- (void)finish:(BOOL)discard {
    if (!snip_core_record_finish(&_bar)) return;
    [self checkPan];
    if (macos_pause_shortcut) macos_pause_shortcut(false);
    [_popup orderOut:nil];
    _discard = discard;
    [_timer invalidate];
    self.needsDisplay = YES;
    if (!_stream) {
        [self cleanup];
        return;
    }
    // ScreenCaptureKit must finish starting before it can be stopped.
    if (_streamPending) {
        [_panel orderOut:nil];
        return;
    }
    [self stopStream];
}

- (void)stopStream {
    CMTime end = host_time();
    if (_moved) dispatch_async(_queue, ^{ self->_after = kCMTimePositiveInfinity; });
    [_stream stopCaptureWithCompletionHandler:^(NSError *error) {
        (void)error;
        dispatch_async(self->_queue, ^{ [self finalizeFile:end]; });
    }];
}

- (void)finishMovie:(CMTime)stop {
    /* With an empty or muted audio track AVAssetWriter can truncate a
     * stationary desktop at the last changed frame, ignoring the end time. */
    CMTime tailTime = CMTimeSubtract(stop, CMTimeMake(1, _bar.fps));
    BOOL extend = _audio && CMTimeCompare(tailTime, _last) > 0;
    if (_pending && _writer.status == AVAssetWriterStatusWriting) {
        _pending = NO;
        if (![_adaptor appendPixelBuffer:_tail withPresentationTime:_last]) {
            if (_writer.status == AVAssetWriterStatusWriting) [_writer cancelWriting];
        } else if (extend && !_video.readyForMoreMediaData) {
            return; /* The ready callback will resume with the duration frame. */
        }
    }
    if (extend && _tail && _writer.status == AVAssetWriterStatusWriting && _video.readyForMoreMediaData) {
        [_adaptor appendPixelBuffer:_tail withPresentationTime:tailTime];
    }
    if (_tail) CVPixelBufferRelease(_tail);
    _tail = NULL;
    if (_writer.status != AVAssetWriterStatusWriting) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self saveRecording:NO]; });
        return;
    }
    if (CMTimeCompare(stop, _last) > 0) [_writer endSessionAtSourceTime:stop];
    [_video markAsFinished];
    [_writer finishWritingWithCompletionHandler:^{
        dispatch_async(dispatch_get_main_queue(), ^{ [self saveRecording:self->_writer.status == AVAssetWriterStatusCompleted]; });
    }];
}

- (void)finalizeFile:(CMTime)end {
    [self closeInput];
    BOOL valid = !_failed && CMTIME_IS_VALID(_last) && !_discard;
    CMTime stop = CMTimeSubtract(CMTimeSubtract(_paused ? _pauseTime : end, _origin), _cut);
    if (valid && _mix) {
        int64_t last = CMTimeConvertScale(stop, AudioRate, kCMTimeRoundingMethod_Default).value;
        last = MIN(last, MAX(_mix->end[0], _mix->end[1]));
        if (last > _mix->head && !_audio.readyForMoreMediaData && _writer.status == AVAssetWriterStatusWriting) {
            [_audio requestMediaDataWhenReadyOnQueue:_queue usingBlock:^{ [self finalizeFile:end]; }];
            return;
        }
        valid = [self flushMix:last];
    }
    if (_silence) CFRelease(_silence);
    if (_gif) {
        if (_tail) CVPixelBufferRelease(_tail);
        _tail = NULL;
        if (valid) valid = [self flushGIF:stop final:YES];
        else snip_core_rec_cancel();
        if (_gifFile && fclose(_gifFile)) valid = NO;
        _gifFile = NULL;
    } else if (valid && _writer.status == AVAssetWriterStatusWriting) {
        [_audio markAsFinished];
        /* A burst of changes just before stop may still fill the encoder.
         * Wait off the main thread for the final slot instead of dropping it. */
        if (_tail && (_pending || !_video.readyForMoreMediaData)) {
            [_video requestMediaDataWhenReadyOnQueue:_queue usingBlock:^{ [self finishMovie:stop]; }];
        } else [self finishMovie:stop];
        return;
    } else {
        if (_tail) CVPixelBufferRelease(_tail);
        [_writer cancelWriting];
        valid = NO;
    }
    dispatch_async(dispatch_get_main_queue(), ^{ [self saveRecording:valid]; });
}

- (int)recordingState {
    return snip_core_record_status(&_bar);
}

- (void)displayChanged {
    if (macos_media_screen_changed(_screen, _screenFrame, _scale)) [self finish:NO];
}

- (BOOL)requestQuit {
    _quitting = YES;
    [self finish:NO];
    return YES;
}

- (void)setStreamPaused:(BOOL)pause {
    BOOL moved = _moved;
    CMTime now = host_time();
    uint64_t ms = (uint64_t)(CACurrentMediaTime() * 1000);
    dispatch_async(_queue, ^{
        BOOL ok = !self->_closed && !self->_failed && self->_paused != pause;
        if (ok) {
            if (pause) {
                self->_pauseTime = now;
                if (moved) self->_after = kCMTimePositiveInfinity;
            } else self->_cut = CMTimeAdd(self->_cut, CMTimeSubtract(now, self->_pauseTime));
            self->_paused = pause;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self != g_recording || !snip_core_record_ack(&self->_bar, ok, ms)) return;
            [self updateFrame];
            if (pause) {
                self->_awaited = kCMTimeInvalid;
                [self positionBar];
            } else {
                [self resumeVideo];
                if (self->_config.showsCursor != self->_bar.cursor) [self updateSource];
            }
            [self updatePopup];
            self.needsDisplay = YES;
        });
    });
}

- (void)performAction:(int)action {
    int effect = snip_core_record_action(&_bar, action, (uint64_t)(CACurrentMediaTime() * 1000));
    switch (effect) {
        case SNIP_FX_IGNORE: return;
        case SNIP_FX_LAYOUT:
            [self updateFrame];
            [self positionBar];
            break;
        case SNIP_FX_CURSOR:
            [self updateSource];
            break;
        case SNIP_FX_COUNTDOWN:
            [self checkPan];
            _panel.alphaValue = 0;
            _panel.ignoresMouseEvents = YES;
            [self updateFrame];
            break;
        case SNIP_FX_START:
        case SNIP_FX_START_COUNTED: {
            [self checkPan];
            _noticesPaused = YES;
            macos_pause_notices(YES);
            _panel.alphaValue = 1;
            _panel.ignoresMouseEvents = NO;
            // Hide before ScreenCaptureKit receives its first frame.
            if (!stop_available) _prefs.rec_toolbar = true;
            if (!_prefs.rec_toolbar) [_panel orderOut:nil];
            [self updateFrame];
            snip_core_record_remember(&_bar);
            [SCShareableContent getShareableContentExcludingDesktopWindows:NO onScreenWindowsOnly:NO
                completionHandler:^(SCShareableContent *content, NSError *error) {
                    (void)error;
                    dispatch_async(dispatch_get_main_queue(), ^{ [self startStream:content]; });
                }];
            break;
        }
        case SNIP_FX_MUTE:
            {
                BOOL muted = _bar.muted;
                dispatch_async(_queue, ^{ self->_muted = muted; });
            }
            break;
        case SNIP_FX_PAUSE_STREAM:
            [self setStreamPaused:YES];
            return;
        case SNIP_FX_RESUME_STREAM:
            _resumeRequested = YES;
            [self updateSource];
            return;
        case SNIP_FX_DISCARD: [self finish:YES]; return;
        case SNIP_FX_SAVE: [self finish:NO]; return;
    }
    [self updatePopup];
    self.needsDisplay = YES;
}

@end

/* Ignore changes on other displays. Screen indices can change independently
 * of the selected display's geometry. */
bool macos_media_screen_changed(NSScreen *source, NSRect frame, CGFloat scale) {
    NSNumber *sid = source.deviceDescription[@"NSScreenNumber"];
    for (NSScreen *screen in NSScreen.screens) {
        if ([screen.deviceDescription[@"NSScreenNumber"] isEqual:sid])
            return !NSEqualRects(frame, screen.frame) || screen.backingScaleFactor != scale;
    }
    return true;
}

void macos_record_display_changed(void) {
    [g_recording displayChanged];
}

/* Prepare the selected region and wait for the user to press Record. */
void macos_record_start(void *ctx, int32_t display_index, snip_rect_t region, bool as_gif) {
    NSScreen *screen = macos_capture_screen(ctx, display_index);
    if (g_recording || !screen) return;
    if (region.right - region.left < 16 || region.bottom - region.top < 16) return;
    g_recording = [[SnipRecordView alloc] initWithFrame:NSMakeRect(0, 0, 1, 1)];
    [g_recording present:screen region:region gif:as_gif];
}

BOOL macos_finish_recording(void) {
    return [g_recording requestQuit];
}


int macos_record_state(void) {
    return [g_recording recordingState];
}

void macos_record_stop_available(bool available) {
    stop_available = available;
    if (!available) [g_recording ensureStopVisible];
}

void macos_record_set_border(bool visible) {
    [g_recording setBorderVisible:visible];
}

void macos_record_command(bool stop) {
    if (macos_record_state() > 0) [g_recording performAction:stop ? SNIP_REC_STOP : SNIP_REC_PAUSE];
}
