// Draws pages of sheet music into a PDF. What is on them is text, one thing to a line, see `page_text_of` in packages/notation.
#import <AppKit/AppKit.h>
#import <CoreText/CoreText.h>

#include "daw_mac.h"

static NSFont *face_named(int face, CGFloat size) {
    static NSString *const names[] = {@"TimesNewRomanPSMT", @"TimesNewRomanPS-BoldMT", @"TimesNewRomanPS-ItalicMT", @"TimesNewRomanPS-BoldItalicMT", @"AppleSymbols"};
    if (face < 0 || face > 4) face = 0;
    return [NSFont fontWithName:names[face] size:size] ?: [NSFont systemFontOfSize:size];
}

static void draw_words(CGContextRef g, NSString *text, double x, double y, double size, int face, int side) {
    // Letters that a font lacks, such as the quarter note of a tempo, come from another one by themselves.
    NSAttributedString *words = [[NSAttributedString alloc] initWithString:text attributes:@{NSFontAttributeName : face_named(face, size)}];
    CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)words);
    double wide = CTLineGetTypographicBounds(line, NULL, NULL, NULL);
    CGContextSaveGState(g);
    CGContextTranslateCTM(g, x - (side == 1 ? wide * 0.5 : side == 2 ? wide : 0), y);
    CGContextScaleCTM(g, 1, -1);
    CGContextSetTextMatrix(g, CGAffineTransformIdentity);
    CGContextSetTextPosition(g, 0, 0);
    CTLineDraw(line, g);
    CGContextRestoreGState(g);
    CFRelease(line);
}

static bool draw_line(CGContextRef g, NSString *line, bool *open) {
    const char *t = line.UTF8String;
    double a, b, c, d, e, f, w;
    int white = 0, face = 0, side = 0, words = 0;
    if (t[0] == 'P') {
        if (sscanf(t, "P %lf %lf", &a, &b) != 2) return false;
        if (*open) CGPDFContextEndPage(g);
        CGRect box = CGRectMake(0, 0, a, b);
        NSData *media = [NSData dataWithBytes:&box length:sizeof box];
        CGPDFContextBeginPage(g, (__bridge CFDictionaryRef) @{(__bridge NSString *)kCGPDFContextMediaBox : media});
        *open = true;
        // From the upper left corner, as everything else here.
        CGContextTranslateCTM(g, 0, b);
        CGContextScaleCTM(g, 1, -1);
        CGContextSetLineCap(g, kCGLineCapRound);
        return true;
    }
    if (!*open) return false;
    if (t[0] == 'L' && sscanf(t, "L %lf %lf %lf %lf %lf %d", &a, &b, &c, &d, &w, &white) == 6) {
        CGContextSetGrayStrokeColor(g, white, 1);
        CGContextSetLineWidth(g, w);
        CGContextMoveToPoint(g, a, b);
        CGContextAddLineToPoint(g, c, d);
        CGContextStrokePath(g);
        return true;
    }
    if (t[0] == 'C' && sscanf(t, "C %lf %lf %lf %lf %lf %lf %lf %d", &a, &b, &c, &d, &e, &f, &w, &white) == 8) {
        CGContextSetGrayStrokeColor(g, white, 1);
        CGContextSetLineWidth(g, w);
        CGContextMoveToPoint(g, a, b);
        CGContextAddQuadCurveToPoint(g, c, d, e, f);
        CGContextStrokePath(g);
        return true;
    }
    if (t[0] == 'B' && sscanf(t, "B %lf %lf %lf %lf %d", &a, &b, &c, &d, &white) == 5) {
        CGContextSetGrayFillColor(g, white, 1);
        CGContextFillRect(g, CGRectMake(a, b, c, d));
        return true;
    }
    if (t[0] == 'W' && sscanf(t, "W %lf %lf %lf %d %d %n", &a, &b, &w, &face, &side, &words) == 5 && words > 0) {
        draw_words(g, @(t + words), a, b, w, face, side);
        return true;
    }
    return false;
}

int32_t daw_app_write_pdf(const uint8_t *path, size_t path_len, const uint8_t *pages, size_t len) {
    @autoreleasepool {
        NSString *file = [[NSString alloc] initWithBytes:path length:path_len encoding:NSUTF8StringEncoding];
        NSString *text = [[NSString alloc] initWithBytes:pages length:len encoding:NSUTF8StringEncoding];
        if (!file || !text) return DAW_ERR_LIMIT;
        NSMutableData *data = [NSMutableData data];
        CGDataConsumerRef to = CGDataConsumerCreateWithCFData((__bridge CFMutableDataRef)data);
        CGContextRef g = CGPDFContextCreate(to, NULL, (__bridge CFDictionaryRef) @{(__bridge NSString *)kCGPDFContextCreator : @"CrimSound"});
        CGDataConsumerRelease(to);
        if (!g) return DAW_ERR_LIMIT;
        bool open = false, good = true;
        for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
            if (line.length) good = draw_line(g, line, &open) && good;
        }
        if (open) CGPDFContextEndPage(g);
        CGPDFContextClose(g);
        CGContextRelease(g);
        if (!good || !open) return DAW_ERR_LIMIT;
        return [data writeToFile:file options:NSDataWritingAtomic error:nil] ? 0 : DAW_ERR_LIMIT;
    }
}
