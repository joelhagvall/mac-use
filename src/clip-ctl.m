// clip-ctl.m - Native Objective-C NSPasteboard CLI (replaces JXA script; ~5-20x faster).
// Commands: info, set-html, set-image, set-files, save-image, get [--html|--text|--files]

#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#include <unistd.h>

static NSString *jsonStr(id obj, BOOL pretty) {
    NSJSONWritingOptions opts = NSJSONWritingWithoutEscapingSlashes | NSJSONWritingSortedKeys;
    if (pretty) opts |= NSJSONWritingPrettyPrinted;
    NSData *d = [NSJSONSerialization dataWithJSONObject:obj options:opts error:nil];
    return d ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : @"{}";
}

static void fail(NSString *msg, int code) __attribute__((noreturn));
static void fail(NSString *msg, int code) {
    NSString *s = [jsonStr(@{@"ok": @NO, @"error": msg ?: @"error"}, NO) stringByAppendingString:@"\n"];
    fputs(s.UTF8String, stderr);
    exit(code);
}

static NSString *readStdin(void) {
    if (isatty(STDIN_FILENO)) return @"";
    NSData *d = [[NSFileHandle fileHandleWithStandardInput] readDataToEndOfFile];
    if (d.length == 0) return @"";
    NSString *s = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
    if (!s) fail(@"Input on stdin is not valid UTF-8", 1);
    return s;
}

static NSString *resolvePayload(NSString *spec) {
    if ([spec isEqualToString:@"-"]) return readStdin();
    if ([spec hasPrefix:@"@"]) {
        NSString *p = [[spec substringFromIndex:1] stringByExpandingTildeInPath];
        NSError *err = nil;
        NSString *s = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:&err];
        if (!s) fail([NSString stringWithFormat:@"Cannot read file: %@", p], 1);
        return s;
    }
    return spec ?: @"";
}

static BOOL isFlagToken(const char *s) {
    if (!s || s[0] != '-' || s[1] == '\0') return NO;
    if (strchr(s, ' ') != NULL || strchr(s, '\n') != NULL || strchr(s, '\r') != NULL) return NO;
    if (s[1] == '-') return isalpha((unsigned char)s[2]);
    return isalpha((unsigned char)s[1]);
}

static NSString *utf8Arg(const char *raw, NSString *label) {
    NSString *s = [NSString stringWithUTF8String:raw];
    if (!s) fail([NSString stringWithFormat:@"%@ is not valid UTF-8", label], 1);
    return s;
}

static NSString *stripHtml(NSString *html) {
    NSString *s = html ?: @"";
    NSRegularExpression *r1 = [NSRegularExpression regularExpressionWithPattern:@"<(style|script)[\\s\\S]*?</\\1>" options:NSRegularExpressionCaseInsensitive error:nil];
    s = [r1 stringByReplacingMatchesInString:s options:0 range:NSMakeRange(0, s.length) withTemplate:@""];
    NSRegularExpression *r2 = [NSRegularExpression regularExpressionWithPattern:@"<(br|/?p|/?div|/?li|/?tr|/?h[1-6])\\b[^>]*>" options:NSRegularExpressionCaseInsensitive error:nil];
    s = [r2 stringByReplacingMatchesInString:s options:0 range:NSMakeRange(0, s.length) withTemplate:@"\n"];
    NSRegularExpression *r3 = [NSRegularExpression regularExpressionWithPattern:@"<[^>]+>" options:0 error:nil];
    s = [r3 stringByReplacingMatchesInString:s options:0 range:NSMakeRange(0, s.length) withTemplate:@""];
    // Decode &amp; LAST so &amp;lt; becomes &lt; instead of double-unescaping into <.
    s = [[[[[[[s stringByReplacingOccurrencesOfString:@"&nbsp;" withString:@" "]
               stringByReplacingOccurrencesOfString:@"&lt;" withString:@"<"]
              stringByReplacingOccurrencesOfString:@"&gt;" withString:@">"]
             stringByReplacingOccurrencesOfString:@"&quot;" withString:@"\""]
            stringByReplacingOccurrencesOfString:@"&#39;" withString:@"'"]
           stringByReplacingOccurrencesOfString:@"&apos;" withString:@"'"]
          stringByReplacingOccurrencesOfString:@"&amp;" withString:@"&"];
    NSRegularExpression *r4 = [NSRegularExpression regularExpressionWithPattern:@"\\n{2,}" options:0 error:nil];
    s = [r4 stringByReplacingMatchesInString:s options:0 range:NSMakeRange(0, s.length) withTemplate:@"\n"];
    return [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

static NSArray<NSString *> *getFileUrls(NSPasteboard *board) {
    NSArray *urls = [board readObjectsForClasses:@[[NSURL class]] options:@{}];
    NSMutableArray *out = [NSMutableArray array];
    for (NSURL *u in urls) {
        if ([u isKindOfClass:[NSURL class]] && u.isFileURL && u.path) [out addObject:u.path];
    }
    return out;
}

#ifndef MAC_USE_VERSION
#define MAC_USE_VERSION "dev"
#endif

static void printUsage(void) {
    puts("clip-ctl: macOS clipboard CLI (HTML, images, Finder files, text)\n\n"
         "Commands:\n"
         "  clip-ctl info\n"
         "  clip-ctl set-text <text|@file|->\n"
         "  clip-ctl set-html <html|@file|-> [--text FALLBACK]\n"
         "  clip-ctl set-image <path>\n"
         "  clip-ctl set-files <path1> [path2 ...]\n"
         "  clip-ctl save-image <out.png>\n"
         "  clip-ctl get [--html|--text|--files]\n"
         "  clip-ctl --version");
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 2) { printUsage(); return 0; }
        for (int i = 1; i < argc; i++) {
            if (strcmp(argv[i], "--") == 0) break;
            if (strcmp(argv[i], "-h") == 0 || strcmp(argv[i], "--help") == 0) {
                printUsage();
                return 0;
            }
        }
        NSString *cmd = utf8Arg(argv[1], @"Command");
        if ([cmd isEqualToString:@"help"]) {
            printUsage();
            return 0;
        }
        if ([cmd isEqualToString:@"--version"] || [cmd isEqualToString:@"-v"] || [cmd isEqualToString:@"version"]) {
            if (argc > 2) fail([NSString stringWithFormat:@"Unknown argument: %s", argv[2]], 1);
            puts(jsonStr(@{@"ok": @YES, @"tool": @"clip-ctl", @"version": @MAC_USE_VERSION}, YES).UTF8String);
            return 0;
        }
        const char *pbEnv = getenv("CLIP_CTL_PASTEBOARD");
        NSPasteboard *board = (pbEnv && *pbEnv)
            ? [NSPasteboard pasteboardWithName:utf8Arg(pbEnv, @"CLIP_CTL_PASTEBOARD")]
            : [NSPasteboard generalPasteboard];

        if ([cmd isEqualToString:@"info"]) {
            if (argc > 2) fail([NSString stringWithFormat:@"Unknown flag: %s", argv[2]], 1);
            NSArray *types = board.types ?: @[];
            NSString *txt = [board stringForType:NSPasteboardTypeString];
            NSString *html = [board stringForType:NSPasteboardTypeHTML];
            NSArray *files = getFileUrls(board);
            id image = [NSNull null];
            NSData *imgData = [board dataForType:NSPasteboardTypePNG] ?: [board dataForType:NSPasteboardTypeTIFF];
            if (imgData) {
                NSBitmapImageRep *rep = [NSBitmapImageRep imageRepWithData:imgData];
                if (rep) {
                    image = @{@"width": @(rep.pixelsWide), @"height": @(rep.pixelsHigh), @"bytes": @(imgData.length)};
                }
            }
            puts(jsonStr(@{
                @"ok": @YES,
                @"types": types,
                @"hasText": txt ? @YES : @NO,
                @"textLength": @(txt.length),
                @"hasHtml": html ? @YES : @NO,
                @"htmlLength": @(html.length),
                @"image": image,
                @"files": files,
            }, YES).UTF8String);
            return 0;
        }

        if ([cmd isEqualToString:@"set-text"]) {
            NSString *spec = nil;
            BOOL stopFlags = NO;
            for (int i = 2; i < argc; i++) {
                if (!stopFlags && strcmp(argv[i], "--") == 0) { stopFlags = YES; continue; }
                if (!stopFlags && isFlagToken(argv[i])) {
                    fail([NSString stringWithFormat:@"Unknown flag: %s", argv[i]], 1);
                } else if (!spec) {
                    spec = utf8Arg(argv[i], @"Text");
                } else {
                    fail([NSString stringWithFormat:@"Unexpected argument: %s", argv[i]], 1);
                }
            }
            BOOL implicitStdin = NO;
            if (!spec) {
                if (!isatty(STDIN_FILENO)) { spec = @"-"; implicitStdin = YES; }
                else fail(@"Usage: clip-ctl set-text <text|@file|->", 1);
            }
            NSString *plain = resolvePayload(spec);
            // C4/G5: Reject empty implicit stdin (e.g. MCP call without stdin or /dev/null) before wiping clipboard.
            if (implicitStdin && plain.length == 0) {
                fail(@"Usage: clip-ctl set-text <text|@file|->", 1);
            }
            [board clearContents];
            [board declareTypes:@[NSPasteboardTypeString] owner:nil];
            BOOL okPlain = [board setString:plain forType:NSPasteboardTypeString];
            if (!okPlain) fail(@"Failed to write text to NSPasteboard", 1);
            puts(jsonStr(@{@"ok": @YES, @"textLength": @(plain.length)}, NO).UTF8String);
            return 0;
        }

        if ([cmd isEqualToString:@"set-html"]) {
            NSString *spec = nil;
            NSString *fallback = @"";
            BOOL stopFlags = NO;
            for (int i = 2; i < argc; i++) {
                if (!stopFlags && strcmp(argv[i], "--") == 0) { stopFlags = YES; continue; }
                if (!stopFlags && strcmp(argv[i], "--text") == 0) {
                    if (i + 1 >= argc) fail(@"--text requires a value", 1);
                    fallback = [NSString stringWithUTF8String:argv[++i]];
                    if (!fallback) fail(@"--text value is not valid UTF-8", 1);
                } else if (!stopFlags && isFlagToken(argv[i])) {
                    fail([NSString stringWithFormat:@"Unknown flag: %s", argv[i]], 1);
                } else if (!spec) {
                    spec = [NSString stringWithUTF8String:argv[i]];
                    if (!spec) fail(@"Argument is not valid UTF-8", 1);
                } else {
                    fail([NSString stringWithFormat:@"Unexpected argument: %s", argv[i]], 1);
                }
            }
            if (!spec) fail(@"Usage: clip-ctl set-html <html|@file|-> [--text FALLBACK]", 1);
            NSString *html = resolvePayload(spec);
            NSString *plain = fallback.length ? fallback : stripHtml(html);
            [board clearContents];
            [board declareTypes:@[NSPasteboardTypeHTML, NSPasteboardTypeString] owner:nil];
            BOOL okHtml = [board setString:html forType:NSPasteboardTypeHTML];
            BOOL okPlain = [board setString:plain forType:NSPasteboardTypeString];
            if (!okHtml || !okPlain) fail(@"Failed to write HTML/text to NSPasteboard", 1);
            puts(jsonStr(@{@"ok": @YES, @"htmlLength": @(html.length), @"textLength": @(plain.length)}, NO).UTF8String);
            return 0;
        }

        if ([cmd isEqualToString:@"set-image"]) {
            NSString *rawPath = nil;
            BOOL stopFlags = NO;
            for (int i = 2; i < argc; i++) {
                if (!stopFlags && strcmp(argv[i], "--") == 0) { stopFlags = YES; continue; }
                if (!stopFlags && argv[i][0] == '-' && argv[i][1] != '\0') {
                    fail([NSString stringWithFormat:@"Unknown flag: %s", argv[i]], 1);
                } else if (!rawPath) {
                    rawPath = utf8Arg(argv[i], @"Image path");
                } else {
                    fail([NSString stringWithFormat:@"Unexpected argument: %s", argv[i]], 1);
                }
            }
            if (!rawPath) fail(@"Usage: clip-ctl set-image <path>", 1);
            NSString *p = [rawPath stringByExpandingTildeInPath];
            NSData *d = [NSData dataWithContentsOfFile:p];
            if (!d) fail([NSString stringWithFormat:@"Cannot read image file: %@", p], 1);
            NSBitmapImageRep *rep = [NSBitmapImageRep imageRepWithData:d];
            if (!rep) fail([NSString stringWithFormat:@"File is not a supported image: %@", p], 1);
            NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
            NSData *tiff = rep.TIFFRepresentation;
            NSMutableArray *types = [NSMutableArray array];
            if (png) [types addObject:NSPasteboardTypePNG];
            if (tiff) [types addObject:NSPasteboardTypeTIFF];
            if (types.count == 0) fail(@"Failed to encode image representations before modifying clipboard", 1);
            [board clearContents];
            [board declareTypes:types owner:nil];
            BOOL okPng = png ? [board setData:png forType:NSPasteboardTypePNG] : YES;
            BOOL okTiff = tiff ? [board setData:tiff forType:NSPasteboardTypeTIFF] : YES;
            if (!okPng || !okTiff) fail(@"Failed to write image data to NSPasteboard", 1);
            puts(jsonStr(@{@"ok": @YES, @"path": p, @"width": @(rep.pixelsWide), @"height": @(rep.pixelsHigh), @"pngBytes": @(png.length)}, NO).UTF8String);
            return 0;
        }

        if ([cmd isEqualToString:@"set-files"]) {
            NSFileManager *fm = [NSFileManager defaultManager];
            NSMutableArray *urls = [NSMutableArray array];
            NSMutableArray *resolved = [NSMutableArray array];
            BOOL stopFlags = NO;
            for (int i = 2; i < argc; i++) {
                if (!stopFlags && strcmp(argv[i], "--") == 0) { stopFlags = YES; continue; }
                if (!stopFlags && argv[i][0] == '-' && argv[i][1] != '\0') {
                    fail([NSString stringWithFormat:@"Unknown flag: %s", argv[i]], 1);
                }
                NSString *raw = utf8Arg(argv[i], @"File path");
                if (raw.length == 0) fail(@"File path cannot be empty", 1);
                NSString *expanded = [raw stringByExpandingTildeInPath];
                // Check filesystem existence BEFORE standardizing so nonexistent/../real is rejected cleanly.
                if (![fm fileExistsAtPath:expanded]) fail([NSString stringWithFormat:@"Path does not exist: %@", expanded], 1);
                NSString *abs = [expanded hasPrefix:@"/"] ? expanded : [fm.currentDirectoryPath stringByAppendingPathComponent:expanded];
                NSURL *base = [NSURL fileURLWithPath:abs];
                NSURL *u = base.URLByStandardizingPath ?: base;
                NSString *p = u.path ?: abs;
                [urls addObject:u];
                [resolved addObject:p];
            }
            if (urls.count == 0) fail(@"Usage: clip-ctl set-files <path1> [path2 ...]", 1);
            [board clearContents];
            if (![board writeObjects:urls]) fail(@"Failed to write file URLs to NSPasteboard", 1);
            puts(jsonStr(@{@"ok": @YES, @"count": @(resolved.count), @"files": resolved}, NO).UTF8String);
            return 0;
        }

        if ([cmd isEqualToString:@"save-image"]) {
            NSString *rawOut = nil;
            BOOL stopFlags = NO;
            for (int i = 2; i < argc; i++) {
                if (!stopFlags && strcmp(argv[i], "--") == 0) { stopFlags = YES; continue; }
                if (!stopFlags && argv[i][0] == '-' && argv[i][1] != '\0') {
                    fail([NSString stringWithFormat:@"Unknown flag: %s", argv[i]], 1);
                } else if (!rawOut) {
                    rawOut = utf8Arg(argv[i], @"Output path");
                } else {
                    fail([NSString stringWithFormat:@"Unexpected argument: %s", argv[i]], 1);
                }
            }
            if (!rawOut) fail(@"Usage: clip-ctl save-image <out.png>", 1);
            NSString *outp = [rawOut stringByExpandingTildeInPath];
            NSData *raw = [board dataForType:NSPasteboardTypePNG] ?: [board dataForType:NSPasteboardTypeTIFF];
            if (!raw) fail(@"No PNG or TIFF image found on clipboard.", 2);
            NSBitmapImageRep *rep = [NSBitmapImageRep imageRepWithData:raw];
            if (!rep) fail(@"Could not decode clipboard image data.", 2);
            NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
            if (!png || png.length < 8) fail(@"Failed to encode clipboard image as valid PNG.", 2);
            if (![png writeToFile:outp atomically:YES]) fail([NSString stringWithFormat:@"Failed to write PNG to: %@", outp], 1);
            puts(jsonStr(@{
                @"ok": @YES, @"path": outp,
                @"width": @(rep.pixelsWide),
                @"height": @(rep.pixelsHigh),
                @"bytes": @(png.length),
            }, NO).UTF8String);
            return 0;
        }

        if ([cmd isEqualToString:@"get"]) {
            BOOL wantHtml = NO, wantText = NO, wantFiles = NO;
            for (int i = 2; i < argc; i++) {
                if (strcmp(argv[i], "--html") == 0) wantHtml = YES;
                else if (strcmp(argv[i], "--files") == 0) wantFiles = YES;
                else if (strcmp(argv[i], "--text") == 0) wantText = YES;
                else fail([NSString stringWithFormat:@"Unknown flag: %s", argv[i]], 1);
            }
            if ((wantHtml ? 1 : 0) + (wantText ? 1 : 0) + (wantFiles ? 1 : 0) > 1) {
                fail(@"Only one of --html, --text, or --files may be specified", 1);
            }
            if (wantHtml) {
                NSString *s = [board stringForType:NSPasteboardTypeHTML];
                if (!s) fail(@"No HTML on clipboard.", 2);
                NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding];
                if (d.length > 0) fwrite(d.bytes, 1, d.length, stdout);
                return 0;
            }
            if (wantFiles) {
                puts(jsonStr(getFileUrls(board), YES).UTF8String);
                return 0;
            }
            NSString *s = [board stringForType:NSPasteboardTypeString];
            if (!s) fail(@"No text on clipboard.", 2);
            NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding];
            if (d.length > 0) fwrite(d.bytes, 1, d.length, stdout);
            return 0;
        }

        fail([NSString stringWithFormat:@"Unknown command: %@", cmd], 1);
    }
}
