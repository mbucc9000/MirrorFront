// MirrorFront — save front-camera photos/videos mirrored (as the preview shows them).
//
// Works at the AVFoundation level instead of hooking PLCameraController, so the
// same code covers Camera.app and the lock-screen camera (which on iOS 6 runs
// inside SpringBoard — that's the process the old tweak missed).
//
// Photos: the pixels are flipped in the capture completion handler. There are
// two capture calls to cover:
//   - Camera.app and the lock screen use the private captureStillImageSurface...
//     call, which hands back IOSurfaces (full photo + preview for thumbnails).
//     1.1.0 missed this one, so Camera photos were not mirrored.
//   - The camera inside other apps (Messages) uses the public JPEG buffer call.
// (1.0 used connection mirroring, which iOS 6 only applies as a mirrored EXIF
// orientation: Photos honors it, Messages strips it when sending.)
// Videos: movie-output connection mirroring.
// The preview layer is left alone; iOS already mirrors it for the front camera.

#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <ImageIO/ImageIO.h>
#import <UIKit/UIKit.h>
#include <objc/runtime.h>
#include <dlfcn.h>
#include <string.h>

static BOOL gApplying = NO;
static int gLogLines = 0;

static void MFLog(NSString *fmt, ...) {
    if (gLogLines++ > 40) return;
    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSString *line = [NSString stringWithFormat:@"%@ [%@] %@\n",
        [NSDate date], [[NSProcessInfo processInfo] processName], msg];
    FILE *f = fopen("/var/mobile/MirrorFront.log", "a");
    if (f) {
        fputs([line UTF8String], f);
        fclose(f);
    } else {
        NSLog(@"[MirrorFront] %@", msg); // sandboxed (Camera, Messages)
    }
}

static BOOL MFIsFront(AVCaptureConnection *c) {
    for (AVCaptureInputPort *port in [c inputPorts]) {
        AVCaptureInput *in = [port input];
        if ([in isKindOfClass:[AVCaptureDeviceInput class]] &&
            [[(AVCaptureDeviceInput *)in device] position] == AVCaptureDevicePositionFront)
            return YES;
    }
    return NO;
}

// Connections whose mirroring we force on (videos only).
static BOOL MFIsFrontOutputConnection(AVCaptureConnection *c) {
    return [[c output] isKindOfClass:[AVCaptureMovieFileOutput class]] && MFIsFront(c);
}

static BOOL MFIsFrontStill(AVCaptureConnection *c) {
    return [[c output] isKindOfClass:[AVCaptureStillImageOutput class]] && MFIsFront(c);
}

// Make sure the still connection isn't EXIF-mirrored as well (1.0's setting can
// linger on a live session), or it would cancel out the pixel flip.
static void MFUnmirrorStill(AVCaptureConnection *c) {
    if (![c isVideoMirroringSupported]) return;
    gApplying = YES;
    @try {
        [c setAutomaticallyAdjustsVideoMirroring:NO];
        [c setVideoMirrored:NO];
    } @catch (NSException *e) {
        MFLog(@"unmirror: exception %@", e);
    }
    gApplying = NO;
}

// Returns a new +1 sample buffer holding the mirrored JPEG, or NULL.
static CMSampleBufferRef MFCreateFlippedBuffer(CMSampleBufferRef sb) {
    CMFormatDescriptionRef fd = CMSampleBufferGetFormatDescription(sb);
    if (!fd || CMFormatDescriptionGetMediaSubType(fd) != kCMVideoCodecType_JPEG) {
        MFLog(@"flip: not a JPEG buffer");
        return NULL;
    }
    CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sb);
    if (!bb) return NULL;
    size_t len = CMBlockBufferGetDataLength(bb);
    NSMutableData *jpeg = [NSMutableData dataWithLength:len];
    if (CMBlockBufferCopyDataBytes(bb, 0, len, [jpeg mutableBytes]) != kCMBlockBufferNoErr) return NULL;

    CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)jpeg, NULL);
    if (!src) return NULL;
    CGImageRef img = CGImageSourceCreateImageAtIndex(src, 0, NULL);
    NSDictionary *props = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src, 0, NULL));
    CFRelease(src);
    if (!img) return NULL;

    // Mirror along the axis that ends up horizontal once the orientation is
    // applied. For 5-8 (sideways: the usual portrait shot) that's the raw
    // buffer's vertical axis.
    int orient = 1;
    CFTypeRef att = CMGetAttachment(sb, kCGImagePropertyOrientation, NULL);
    if (att && CFGetTypeID(att) == CFNumberGetTypeID())
        orient = [(__bridge NSNumber *)att intValue];
    else if (props[(__bridge NSString *)kCGImagePropertyOrientation])
        orient = [props[(__bridge NSString *)kCGImagePropertyOrientation] intValue];
    BOOL sideways = (orient >= 5 && orient <= 8);

    size_t w = CGImageGetWidth(img), h = CGImageGetHeight(img);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(NULL, w, h, 8, 0, cs, kCGImageAlphaNoneSkipLast);
    CGColorSpaceRelease(cs);
    if (!ctx) {
        CGImageRelease(img);
        return NULL;
    }
    if (sideways) {
        CGContextTranslateCTM(ctx, 0, h);
        CGContextScaleCTM(ctx, 1, -1);
    } else {
        CGContextTranslateCTM(ctx, w, 0);
        CGContextScaleCTM(ctx, -1, 1);
    }
    CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), img);
    CGImageRelease(img);
    CGImageRef flipped = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    if (!flipped) return NULL;

    NSMutableData *out = [NSMutableData data];
    CGImageDestinationRef dst = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)out, CFSTR("public.jpeg"), 1, NULL);
    NSMutableDictionary *outProps = [props mutableCopy] ?: [NSMutableDictionary dictionary];
    outProps[(__bridge NSString *)kCGImageDestinationLossyCompressionQuality] = @0.93;
    BOOL ok = NO;
    if (dst) {
        CGImageDestinationAddImage(dst, flipped, (__bridge CFDictionaryRef)outProps);
        ok = CGImageDestinationFinalize(dst);
        CFRelease(dst);
    }
    CGImageRelease(flipped);
    if (!ok) return NULL;

    CMBlockBufferRef nbb = NULL;
    size_t nlen = [out length];
    if (CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, nlen, kCFAllocatorDefault, NULL, 0, nlen,
            kCMBlockBufferAssureMemoryNowFlag, &nbb) != kCMBlockBufferNoErr) return NULL;
    CMBlockBufferReplaceDataBytes([out bytes], nbb, 0, nlen);

    CMSampleTimingInfo timing = kCMTimingInfoInvalid;
    CMSampleBufferGetSampleTimingInfo(sb, 0, &timing);
    CMSampleBufferRef nsb = NULL;
    OSStatus st = CMSampleBufferCreate(kCFAllocatorDefault, nbb, true, NULL, NULL, fd, 1, 1, &timing, 1, &nlen, &nsb);
    CFRelease(nbb);
    if (st != noErr || !nsb) {
        MFLog(@"flip: CMSampleBufferCreate failed %d", (int)st);
        return NULL;
    }
    // EXIF, orientation etc. live in the attachments; carry them all over.
    CFDictionaryRef a1 = CMCopyDictionaryOfAttachments(kCFAllocatorDefault, sb, kCMAttachmentMode_ShouldPropagate);
    if (a1) {
        CMSetAttachments(nsb, a1, kCMAttachmentMode_ShouldPropagate);
        CFRelease(a1);
    }
    CFDictionaryRef a2 = CMCopyDictionaryOfAttachments(kCFAllocatorDefault, sb, kCMAttachmentMode_ShouldNotPropagate);
    if (a2) {
        CMSetAttachments(nsb, a2, kCMAttachmentMode_ShouldNotPropagate);
        CFRelease(a2);
    }
    MFLog(@"flip: %zux%zu orient %d -> %zu bytes", w, h, orient, nlen);
    return nsb;
}

// ---- IOSurface photos (Camera.app, lock screen) ----

typedef void *MFSurface;
static int (*sLock)(MFSurface, uint32_t, uint32_t *);
static int (*sUnlock)(MFSurface, uint32_t, uint32_t *);
static void *(*sBase)(MFSurface);
static void *(*sBasePlane)(MFSurface, size_t);
static size_t (*sWidth)(MFSurface);
static size_t (*sHeight)(MFSurface);
static size_t (*sRow)(MFSurface);
static size_t (*sWidthPlane)(MFSurface, size_t);
static size_t (*sHeightPlane)(MFSurface, size_t);
static size_t (*sRowPlane)(MFSurface, size_t);
static size_t (*sAlloc)(MFSurface);
static uint32_t (*sFormat)(MFSurface);

static BOOL MFLoadSurfaceAPI(void) {
    static int state = 0; // 0 not tried, 1 ok, -1 missing
    if (state) return state > 0;
    void *h = dlopen("/System/Library/PrivateFrameworks/IOSurface.framework/IOSurface", RTLD_LAZY);
    if (h) {
        sLock = dlsym(h, "IOSurfaceLock");
        sUnlock = dlsym(h, "IOSurfaceUnlock");
        sBase = dlsym(h, "IOSurfaceGetBaseAddress");
        sBasePlane = dlsym(h, "IOSurfaceGetBaseAddressOfPlane");
        sWidth = dlsym(h, "IOSurfaceGetWidth");
        sHeight = dlsym(h, "IOSurfaceGetHeight");
        sRow = dlsym(h, "IOSurfaceGetBytesPerRow");
        sWidthPlane = dlsym(h, "IOSurfaceGetWidthOfPlane");
        sHeightPlane = dlsym(h, "IOSurfaceGetHeightOfPlane");
        sRowPlane = dlsym(h, "IOSurfaceGetBytesPerRowOfPlane");
        sAlloc = dlsym(h, "IOSurfaceGetAllocSize");
        sFormat = dlsym(h, "IOSurfaceGetPixelFormat");
    }
    BOOL ok = sLock && sUnlock && sBase && sBasePlane && sWidth && sHeight && sRow &&
        sWidthPlane && sHeightPlane && sRowPlane && sAlloc && sFormat;
    state = ok ? 1 : -1;
    if (!ok) MFLog(@"IOSurface functions missing");
    return ok;
}

// Mirror raw pixels in place. vertical = swap rows, else reverse each row.
static BOOL MFFlipRaw(uint8_t *base, size_t w, size_t h, size_t row, size_t bpp, BOOL vertical) {
    if (!base || !w || !h || w * bpp > row) return NO;
    if (vertical) {
        uint8_t *tmp = malloc(row);
        if (!tmp) return NO;
        for (size_t y = 0; y < h / 2; y++) {
            uint8_t *a = base + y * row, *b = base + (h - 1 - y) * row;
            memcpy(tmp, a, w * bpp);
            memcpy(a, b, w * bpp);
            memcpy(b, tmp, w * bpp);
        }
        free(tmp);
        return YES;
    }
    for (size_t y = 0; y < h; y++) {
        uint8_t *a = base + y * row, *b = a + (w - 1) * bpp;
        for (; a < b; a += bpp, b -= bpp) {
            for (size_t i = 0; i < bpp; i++) {
                uint8_t t = a[i];
                a[i] = b[i];
                b[i] = t;
            }
        }
    }
    return YES;
}

static NSData *MFFlipJPEG(NSData *jpeg, BOOL vertical, double quality) {
    CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)jpeg, NULL);
    if (!src) return nil;
    CGImageRef img = CGImageSourceCreateImageAtIndex(src, 0, NULL);
    NSDictionary *props = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src, 0, NULL));
    CFRelease(src);
    if (!img) return nil;
    size_t w = CGImageGetWidth(img), h = CGImageGetHeight(img);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(NULL, w, h, 8, 0, cs, kCGImageAlphaNoneSkipLast);
    CGColorSpaceRelease(cs);
    if (!ctx) {
        CGImageRelease(img);
        return nil;
    }
    CGContextTranslateCTM(ctx, vertical ? 0 : w, vertical ? h : 0);
    CGContextScaleCTM(ctx, vertical ? 1 : -1, vertical ? -1 : 1);
    CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), img);
    CGImageRelease(img);
    CGImageRef flipped = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    if (!flipped) return nil;
    NSMutableData *out = [NSMutableData data];
    CGImageDestinationRef dst = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)out, CFSTR("public.jpeg"), 1, NULL);
    BOOL ok = NO;
    if (dst) {
        NSMutableDictionary *outProps = [props mutableCopy] ?: [NSMutableDictionary dictionary];
        outProps[(__bridge NSString *)kCGImageDestinationLossyCompressionQuality] = @(quality);
        CGImageDestinationAddImage(dst, flipped, (__bridge CFDictionaryRef)outProps);
        ok = CGImageDestinationFinalize(dst);
        CFRelease(dst);
    }
    CGImageRelease(flipped);
    return ok ? out : nil;
}

// Mirror a capture surface in place. *size is the byte count the Camera passes
// along with it; it only changes for JPEG surfaces. On failure nothing changes.
static BOOL MFFlipSurface(MFSurface s, unsigned long *size, BOOL vertical, NSString *what) {
    if (!s || !MFLoadSurfaceAPI()) return NO;
    int err = sLock(s, 0, NULL);
    if (err) {
        MFLog(@"%@: lock failed %d", what, err);
        return NO;
    }
    BOOL ok = NO;
    uint32_t fmt = sFormat(s);
    size_t alloc = sAlloc(s);
    unsigned long was = *size;
    uint8_t *base = sBase(s);
    if (base && was > 4 && was <= alloc && base[0] == 0xFF && base[1] == 0xD8 && base[2] == 0xFF) {
        NSData *jpeg = [NSData dataWithBytes:base length:was];
        double q[] = { 0.93, 0.85, 0.75 };
        for (int i = 0; i < 3 && !ok; i++) {
            @autoreleasepool {
                NSData *out = MFFlipJPEG(jpeg, vertical, q[i]);
                if (!out) break;
                if ([out length] <= alloc) {
                    memcpy(base, [out bytes], [out length]);
                    *size = [out length];
                    ok = YES;
                }
            }
        }
    } else if (fmt == 'BGRA') {
        ok = MFFlipRaw(base, sWidth(s), sHeight(s), sRow(s), 4, vertical);
    } else if (fmt == '420f' || fmt == '420v') {
        ok = MFFlipRaw(sBasePlane(s, 0), sWidthPlane(s, 0), sHeightPlane(s, 0), sRowPlane(s, 0), 1, vertical) &&
            MFFlipRaw(sBasePlane(s, 1), sWidthPlane(s, 1), sHeightPlane(s, 1), sRowPlane(s, 1), 2, vertical);
    }
    MFLog(@"%@: %@ fmt %08x %lux%lu row %lu alloc %lu size %lu -> %lu %@", what, ok ? @"flipped" : @"NOT flipped",
        fmt, (unsigned long)sWidth(s), (unsigned long)sHeight(s), (unsigned long)sRow(s), (unsigned long)alloc,
        was, *size, vertical ? @"vertical" : @"horizontal");
    sUnlock(s, 0, NULL);
    return ok;
}

// The capture animation shows the preview surface, and for the front camera
// PLCameraView mirrors it itself (setupAnimatePreviewDown:flipImage:). Keep an
// unmirrored copy for it, or the two flips cancel out and the picture flashes
// unmirrored. A copy (not flipImage:NO) stays right in landscape too.
static UIImage *gAnimationImage = nil;

static void MFSetAnimationImage(UIImage *image) {
    @synchronized ([UIImage class]) {
        gAnimationImage = image;
    }
}

static UIImage *MFTakeAnimationImage(void) {
    @synchronized ([UIImage class]) {
        UIImage *image = gAnimationImage;
        gAnimationImage = nil;
        return image;
    }
}

static UIImage *MFCopyBGRASurface(MFSurface s) {
    if (!s || !MFLoadSurfaceAPI() || sFormat(s) != 'BGRA') return nil;
    if (sLock(s, 1, NULL)) return nil; // 1 = read only
    size_t w = sWidth(s), h = sHeight(s), row = sRow(s);
    void *base = sBase(s);
    NSData *data = (base && w && h && row >= w * 4 && row * h <= sAlloc(s)) ? [NSData dataWithBytes:base length:row * h] : nil;
    sUnlock(s, 1, NULL);
    if (!data) return nil;
    CGDataProviderRef dp = CGDataProviderCreateWithCFData((__bridge CFDataRef)data);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGImageRef cg = CGImageCreate(w, h, 8, 32, row, cs, (CGBitmapInfo)kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little,
        dp, NULL, false, kCGRenderingIntentDefault);
    CGColorSpaceRelease(cs);
    CGDataProviderRelease(dp);
    if (!cg) return nil;
    UIImage *image = [UIImage imageWithCGImage:cg scale:1 orientation:UIImageOrientationUp];
    CGImageRelease(cg);
    return image;
}

static void MFApply(AVCaptureConnection *c, NSString *why) {
    if (!MFIsFrontOutputConnection(c)) return;
    if (![c isVideoMirroringSupported]) {
        MFLog(@"%@: mirroring not supported on %@", why, NSStringFromClass([[c output] class]));
        return;
    }
    if ([c isVideoMirrored] && ![c automaticallyAdjustsVideoMirroring]) return;
    gApplying = YES;
    @try {
        [c setAutomaticallyAdjustsVideoMirroring:NO];
        [c setVideoMirrored:YES];
        MFLog(@"%@: mirrored %@", why, NSStringFromClass([[c output] class]));
    } @catch (NSException *e) {
        MFLog(@"%@: exception %@", why, e);
    }
    gApplying = NO;
}

static void MFApplySession(AVCaptureSession *s, NSString *why) {
    for (AVCaptureOutput *out in [s outputs]) {
        for (AVCaptureConnection *c in [out connections]) {
            MFApply(c, why);
        }
    }
}

%hook AVCaptureSession

- (void)commitConfiguration
{
    %orig;
    MFApplySession(self, @"commit");
}

- (void)startRunning
{
    MFApplySession(self, @"start");
    %orig;
}

- (void)addInput:(AVCaptureInput *)input
{
    %orig;
    MFApplySession(self, @"addInput");
}

- (void)addOutput:(AVCaptureOutput *)output
{
    %orig;
    MFApplySession(self, @"addOutput");
}

%end

// Stop PhotoLibrary from switching it back.
%hook AVCaptureConnection

- (void)setAutomaticallyAdjustsVideoMirroring:(BOOL)value
{
    if (!gApplying && value && MFIsFrontOutputConnection(self)) {
        %orig(NO);
        return;
    }
    %orig;
}

- (void)setVideoMirrored:(BOOL)value
{
    if (!gApplying && !value && MFIsFrontOutputConnection(self)) {
        MFApply(self, @"setVideoMirrored");
        return;
    }
    %orig;
}

%end

%hook AVCaptureStillImageOutput

- (void)captureStillImageAsynchronouslyFromConnection:(AVCaptureConnection *)connection completionHandler:(void (^)(CMSampleBufferRef, NSError *))handler
{
    if (!handler || !MFIsFrontStill(connection)) {
        %orig;
        return;
    }
    MFUnmirrorStill(connection);
    void (^orig)(CMSampleBufferRef, NSError *) = [handler copy];
    %orig(connection, ^(CMSampleBufferRef sb, NSError *err) {
        CMSampleBufferRef flipped = NULL;
        if (sb && !err) {
            @try {
                flipped = MFCreateFlippedBuffer(sb);
            } @catch (NSException *e) {
                MFLog(@"flip: exception %@", e);
            }
        }
        orig(flipped ?: sb, err);
        if (flipped) CFRelease(flipped);
    });
}

// Camera.app and the lock-screen camera. Private: hands back the photo and its
// preview as IOSurfaces.
- (void)captureStillImageSurfaceAsynchronouslyFromConnection:(AVCaptureConnection *)connection completionHandler:(void (^)(void *, unsigned long, void *, unsigned long, CFDictionaryRef, NSError *))handler
{
    MFSetAnimationImage(nil);
    if (!handler || !MFIsFrontStill(connection)) {
        %orig;
        return;
    }
    MFUnmirrorStill(connection);
    void (^orig)(void *, unsigned long, void *, unsigned long, CFDictionaryRef, NSError *) = [handler copy];
    %orig(connection, ^(void *photo, unsigned long photoSize, void *preview, unsigned long previewSize, CFDictionaryRef props, NSError *err) {
        if (photo && !err) {
            @try {
                int orient = 1;
                CFTypeRef o = props ? CFDictionaryGetValue(props, kCGImagePropertyOrientation) : NULL;
                if (o && CFGetTypeID(o) == CFNumberGetTypeID()) orient = [(__bridge NSNumber *)o intValue];
                BOOL sideways = (orient >= 5 && orient <= 8);
                MFLog(@"surface photo, orient %d", orient);
                if (MFFlipSurface(photo, &photoSize, sideways, @"photo") && preview) {
                    UIImage *unmirrored = MFCopyBGRASurface(preview);
                    if (MFFlipSurface(preview, &previewSize, sideways, @"preview"))
                        MFSetAnimationImage(unmirrored);
                }
            } @catch (NSException *e) {
                MFLog(@"surface: exception %@", e);
            }
        }
        orig(photo, photoSize, preview, previewSize, props, err);
    });
}

%end

%hook AVCaptureMovieFileOutput

- (void)startRecordingToOutputFileURL:(NSURL *)url recordingDelegate:(id<AVCaptureFileOutputRecordingDelegate>)delegate
{
    for (AVCaptureConnection *c in [self connections]) {
        MFApply(c, @"record");
    }
    %orig;
}

%end

%group CameraView
%hook PLCameraView

- (void)_openIrisAndAnimatePreviewImage:(UIImage *)image
{
    UIImage *unmirrored = MFTakeAnimationImage();
    if (image && unmirrored) {
        MFLog(@"animation: using unmirrored copy");
        %orig(unmirrored);
        return;
    }
    %orig;
}

%end
%end

%ctor {
    MFLog(@"loaded");
    %init;
    // Not every process we load into has PhotoLibrary.framework.
    if (objc_getClass("PLCameraView")) {
        %init(CameraView);
    } else {
        MFLog(@"PLCameraView not loaded here");
    }
}
