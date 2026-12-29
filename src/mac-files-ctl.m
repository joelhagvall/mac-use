// mac-files-ctl.m - Native Foundation-only Finder tags CLI + headless iWork export (~12-50x faster than JXA).
// Commands: tags-get, tags-add, tags-rm, tags-find [--missing], export

#import <Foundation/Foundation.h>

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

static NSString *utf8Arg(const char *raw, NSString *label) {
    NSString *s = [NSString stringWithUTF8String:raw];
    if (!s) fail([NSString stringWithFormat:@"%@ is not valid UTF-8", label], 1);
    return s;
}

static NSString *validateTagArg(const char *raw) {
    NSString *t = utf8Arg(raw, @"Tag");
    if ([[t stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] length] == 0) {
        fail(@"Tag cannot be empty", 1);
    }
    if ([t rangeOfCharacterFromSet:[NSCharacterSet newlineCharacterSet]].location != NSNotFound) {
        fail(@"Tag cannot contain newline characters", 1);
    }
    return t;
}

static NSString *expandPath(const char *raw) {
    NSString *s = utf8Arg(raw, @"Path");
    if (s.length == 0) fail(@"Path cannot be empty", 1);
    NSString *expanded = [s hasPrefix:@"~"] ? [s stringByExpandingTildeInPath] : s;
    if ([expanded hasPrefix:@"/"]) return expanded;
    return [[[NSFileManager defaultManager] currentDirectoryPath] stringByAppendingPathComponent:expanded];
}

static NSArray<NSString *> *readTagsOrFail(NSURL *url) {
    id val = nil;
    NSError *err = nil;
    if (![url getResourceValue:&val forKey:NSURLTagNamesKey error:&err]) {
        fail([NSString stringWithFormat:@"Failed to read Finder tags for %@: %@", url.path, err.localizedDescription], 1);
    }
    return [val isKindOfClass:[NSArray class]] ? val : @[];
}

static NSArray<NSString *> *writeTagsVerified(NSURL *url, NSArray<NSString *> *tags) {
    NSError *err = nil;
    if (![url setResourceValue:tags forKey:NSURLTagNamesKey error:&err]) {
        fail([NSString stringWithFormat:@"Failed to set Finder tags: %@", err.localizedDescription], 1);
    }
    [url removeCachedResourceValueForKey:NSURLTagNamesKey];
    NSArray<NSString *> *after = readTagsOrFail(url);
    NSSet *want = [NSSet setWithArray:tags];
    NSSet *got = [NSSet setWithArray:after];
    if (![want isEqualToSet:got]) {
        fail([NSString stringWithFormat:@"Finder tags verification mismatch on %@", url.path], 1);
    }
    return after;
}

#ifndef MAC_USE_VERSION
#define MAC_USE_VERSION "dev"
#endif

static void printUsage(void) {
    puts("mac-files-ctl: Finder tags and headless Numbers/Pages/Keynote export\n\n"
         "Commands:\n"
         "  mac-files-ctl tags-get [--compact] <path...>\n"
         "  mac-files-ctl tags-add [--compact] <tag> <path...>\n"
         "  mac-files-ctl tags-rm [--compact] <tag> <path...>\n"
         "  mac-files-ctl tags-edit [--add <tag>]... [--rm <tag>]... [--compact] <path...>\n"
         "  mac-files-ctl tags-find <tag> <dir> [--missing]\n"
         "  mac-files-ctl export <in.numbers|pages|key> <out.pdf|csv|xlsx|docx|pptx>\n"
         "  mac-files-ctl --version");
}

static void printTagsCompact(NSArray<NSDictionary *> *files) {
    for (NSDictionary *entry in files) {
        NSString *p = entry[@"path"] ?: @"";
        NSArray<NSString *> *tags = entry[@"tags"] ?: @[];
        NSString *tStr = tags.count > 0 ? [tags componentsJoinedByString:@", "] : @"(none)";
        printf("%s: %s\n", p.lastPathComponent.UTF8String, tStr.UTF8String);
    }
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
            puts(jsonStr(@{@"ok": @YES, @"tool": @"mac-files-ctl", @"version": @MAC_USE_VERSION}, YES).UTF8String);
            return 0;
        }
        NSFileManager *fm = [NSFileManager defaultManager];

        if ([cmd isEqualToString:@"tags-get"]) {
            NSMutableArray<NSString *> *paths = [NSMutableArray array];
            BOOL compact = NO, stopFlags = NO;
            for (int i = 2; i < argc; i++) {
                if (!stopFlags && strcmp(argv[i], "--") == 0) { stopFlags = YES; continue; }
                if (!stopFlags && strcmp(argv[i], "--compact") == 0) { compact = YES; continue; }
                if (!stopFlags && argv[i][0] == '-' && argv[i][1] != '\0') fail([NSString stringWithFormat:@"Unknown flag: %s", argv[i]], 1);
                NSString *p = expandPath(argv[i]);
                if (![fm fileExistsAtPath:p]) fail([NSString stringWithFormat:@"Path does not exist: %@", p], 1);
                [paths addObject:p];
            }
            if (paths.count == 0) fail(@"Usage: mac-files-ctl tags-get [--compact] <path...>", 1);
            NSMutableArray *out = [NSMutableArray array];
            for (NSString *p in paths) {
                [out addObject:@{@"path": p, @"tags": readTagsOrFail([NSURL fileURLWithPath:p])}];
            }
            if (compact) printTagsCompact(out);
            else puts(jsonStr(out, YES).UTF8String);
            return 0;
        }

        if ([cmd isEqualToString:@"tags-add"]) {
            NSString *tag = nil;
            NSMutableArray<NSString *> *paths = [NSMutableArray array];
            BOOL compact = NO, stopFlags = NO;
            for (int i = 2; i < argc; i++) {
                if (!stopFlags && strcmp(argv[i], "--") == 0) { stopFlags = YES; continue; }
                if (!stopFlags && strcmp(argv[i], "--compact") == 0) { compact = YES; continue; }
                if (!stopFlags && argv[i][0] == '-' && argv[i][1] != '\0') fail([NSString stringWithFormat:@"Unknown flag: %s", argv[i]], 1);
                if (!tag) tag = validateTagArg(argv[i]);
                else {
                    NSString *p = expandPath(argv[i]);
                    if (![fm fileExistsAtPath:p]) fail([NSString stringWithFormat:@"Path does not exist: %@", p], 1);
                    [paths addObject:p];
                }
            }
            if (!tag || paths.count == 0) fail(@"Usage: mac-files-ctl tags-add [--compact] <tag> <path...>", 1);
            NSMutableArray *out = [NSMutableArray array];
            NSString *tagLower = tag.lowercaseString;
            for (NSString *p in paths) {
                NSURL *u = [NSURL fileURLWithPath:p];
                NSMutableArray *tags = [readTagsOrFail(u) mutableCopy];
                NSArray *finalTags = tags;
                BOOL exists = NO;
                for (NSString *existing in tags) {
                    if ([existing.lowercaseString isEqualToString:tagLower]) { exists = YES; break; }
                }
                if (!exists) {
                    [tags addObject:tag];
                    finalTags = writeTagsVerified(u, tags);
                }
                [out addObject:@{@"path": p, @"tags": finalTags}];
            }
            if (compact) printTagsCompact(out);
            else puts(jsonStr(@{@"ok": @YES, @"added": tag, @"files": out}, YES).UTF8String);
            return 0;
        }

        if ([cmd isEqualToString:@"tags-rm"]) {
            NSString *tag = nil;
            NSMutableArray<NSString *> *paths = [NSMutableArray array];
            BOOL compact = NO, stopFlags = NO;
            for (int i = 2; i < argc; i++) {
                if (!stopFlags && strcmp(argv[i], "--") == 0) { stopFlags = YES; continue; }
                if (!stopFlags && strcmp(argv[i], "--compact") == 0) { compact = YES; continue; }
                if (!stopFlags && argv[i][0] == '-' && argv[i][1] != '\0') fail([NSString stringWithFormat:@"Unknown flag: %s", argv[i]], 1);
                if (!tag) tag = utf8Arg(argv[i], @"Tag");
                else {
                    NSString *p = expandPath(argv[i]);
                    if (![fm fileExistsAtPath:p]) fail([NSString stringWithFormat:@"Path does not exist: %@", p], 1);
                    [paths addObject:p];
                }
            }
            if (!tag || paths.count == 0) fail(@"Usage: mac-files-ctl tags-rm [--compact] <tag> <path...>", 1);
            NSMutableArray *out = [NSMutableArray array];
            for (NSString *p in paths) {
                NSURL *u = [NSURL fileURLWithPath:p];
                NSMutableArray *next = [NSMutableArray array];
                NSString *tagLower = tag.lowercaseString;
                for (NSString *t in readTagsOrFail(u)) {
                    if (![t.lowercaseString isEqualToString:tagLower]) [next addObject:t];
                }
                NSArray *finalTags = writeTagsVerified(u, next);
                [out addObject:@{@"path": p, @"tags": finalTags}];
            }
            if (compact) printTagsCompact(out);
            else puts(jsonStr(@{@"ok": @YES, @"removed": tag, @"files": out}, YES).UTF8String);
            return 0;
        }

        if ([cmd isEqualToString:@"tags-edit"]) {
            NSMutableArray<NSString *> *toAdd = [NSMutableArray array];
            NSMutableArray<NSString *> *toRm = [NSMutableArray array];
            NSMutableArray<NSString *> *paths = [NSMutableArray array];
            BOOL compact = NO, stopFlags = NO;
            for (int i = 2; i < argc; i++) {
                if (!stopFlags && strcmp(argv[i], "--") == 0) { stopFlags = YES; continue; }
                if (!stopFlags && strcmp(argv[i], "--compact") == 0) { compact = YES; continue; }
                if (!stopFlags && strcmp(argv[i], "--add") == 0) {
                    if (i + 1 >= argc) fail(@"--add requires a tag", 1);
                    [toAdd addObject:validateTagArg(argv[++i])];
                    continue;
                }
                if (!stopFlags && strcmp(argv[i], "--rm") == 0) {
                    if (i + 1 >= argc) fail(@"--rm requires a tag", 1);
                    [toRm addObject:utf8Arg(argv[++i], @"Tag")];
                    continue;
                }
                if (!stopFlags && argv[i][0] == '-' && argv[i][1] != '\0') fail([NSString stringWithFormat:@"Unknown flag: %s", argv[i]], 1);
                NSString *p = expandPath(argv[i]);
                if (![fm fileExistsAtPath:p]) fail([NSString stringWithFormat:@"Path does not exist: %@", p], 1);
                [paths addObject:p];
            }
            if ((toAdd.count == 0 && toRm.count == 0) || paths.count == 0) {
                fail(@"Usage: mac-files-ctl tags-edit [--add <tag>]... [--rm <tag>]... [--compact] <path...>", 1);
            }
            NSMutableSet<NSString *> *rmLower = [NSMutableSet set];
            for (NSString *t in toRm) [rmLower addObject:t.lowercaseString];
            NSMutableArray *out = [NSMutableArray array];
            for (NSString *p in paths) {
                NSURL *u = [NSURL fileURLWithPath:p];
                NSMutableArray<NSString *> *next = [NSMutableArray array];
                NSMutableSet<NSString *> *seenLower = [NSMutableSet set];
                for (NSString *t in readTagsOrFail(u)) {
                    NSString *tl = t.lowercaseString;
                    if (![rmLower containsObject:tl]) {
                        [next addObject:t];
                        [seenLower addObject:tl];
                    }
                }
                for (NSString *t in toAdd) {
                    NSString *tl = t.lowercaseString;
                    if (![seenLower containsObject:tl]) {
                        [next addObject:t];
                        [seenLower addObject:tl];
                    }
                }
                NSArray *finalTags = writeTagsVerified(u, next);
                [out addObject:@{@"path": p, @"tags": finalTags}];
            }
            if (compact) printTagsCompact(out);
            else puts(jsonStr(@{@"ok": @YES, @"added": toAdd, @"removed": toRm, @"files": out}, YES).UTF8String);
            return 0;
        }

        if ([cmd isEqualToString:@"tags-find"]) {
            NSString *tag = nil, *dir = nil;
            BOOL invert = NO, stopFlags = NO;
            for (int i = 2; i < argc; i++) {
                if (!stopFlags && strcmp(argv[i], "--") == 0) { stopFlags = YES; continue; }
                if (!stopFlags && strcmp(argv[i], "--missing") == 0) invert = YES;
                else if (!stopFlags && argv[i][0] == '-' && argv[i][1] != '\0') fail([NSString stringWithFormat:@"Unknown flag: %s", argv[i]], 1);
                else if (!tag) tag = utf8Arg(argv[i], @"Tag");
                else if (!dir) dir = expandPath(argv[i]);
                else fail([NSString stringWithFormat:@"Unexpected argument: %s", argv[i]], 1);
            }
            if (!tag || !dir) fail(@"Usage: mac-files-ctl tags-find <tag> <dir> [--missing]", 1);
            BOOL isDir = NO;
            if (![fm fileExistsAtPath:dir isDirectory:&isDir] || !isDir) {
                fail([NSString stringWithFormat:@"Directory not found: %@", dir], 1);
            }
            NSString *needle = tag.lowercaseString;
            NSMutableArray *matches = [NSMutableArray array];
            NSDirectoryEnumerator *en = [fm enumeratorAtURL:[NSURL fileURLWithPath:dir]
                                 includingPropertiesForKeys:@[NSURLTagNamesKey, NSURLIsRegularFileKey]
                                                    options:NSDirectoryEnumerationSkipsHiddenFiles
                                               errorHandler:nil];
            for (NSURL *item in en) {
                NSNumber *isReg = nil;
                if (![item getResourceValue:&isReg forKey:NSURLIsRegularFileKey error:nil] || ![isReg boolValue]) continue;
                id rawTags = nil;
                NSError *tErr = nil;
                if (![item getResourceValue:&rawTags forKey:NSURLTagNamesKey error:&tErr]) continue;
                NSArray *tags = [rawTags isKindOfClass:[NSArray class]] ? rawTags : @[];
                BOOL has = NO;
                for (NSString *t in tags) {
                    if ([t.lowercaseString isEqualToString:needle]) { has = YES; break; }
                }
                if (invert ? !has : has) {
                    [matches addObject:@{@"path": item.path ?: @"", @"tags": tags}];
                }
            }
            puts(jsonStr(@{@"ok": @YES, @"dir": dir, @"tag": tag, @"mode": invert ? @"missing" : @"has", @"count": @(matches.count), @"files": matches}, YES).UTF8String);
            return 0;
        }

        if ([cmd isEqualToString:@"export"]) {
            NSString *inp = nil, *outp = nil;
            BOOL stopFlags = NO;
            for (int i = 2; i < argc; i++) {
                if (!stopFlags && strcmp(argv[i], "--") == 0) { stopFlags = YES; continue; }
                if (!stopFlags && argv[i][0] == '-' && argv[i][1] != '\0') fail([NSString stringWithFormat:@"Unknown flag: %s", argv[i]], 1);
                else if (!inp) inp = expandPath(argv[i]);
                else if (!outp) outp = expandPath(argv[i]);
                else fail([NSString stringWithFormat:@"Unexpected argument: %s", argv[i]], 1);
            }
            if (!inp || !outp) fail(@"Usage: mac-files-ctl export <in.numbers|pages|key> <out.pdf|csv|xlsx|docx|pptx>", 1);
            if (![fm fileExistsAtPath:inp]) fail([NSString stringWithFormat:@"Input file not found: %@", inp], 1);
            NSDictionary *appMap = @{
                @"numbers": @{@"app": @"Numbers", @"fmt": @{@"pdf": @"PDF", @"csv": @"CSV", @"xlsx": @"Microsoft Excel", @"numbers": @"Numbers 09"}},
                @"pages":   @{@"app": @"Pages",   @"fmt": @{@"pdf": @"PDF", @"docx": @"Microsoft Word", @"txt": @"unformatted text", @"epub": @"EPUB", @"rtf": @"formatted text"}},
                @"key":     @{@"app": @"Keynote", @"fmt": @{@"pdf": @"PDF", @"pptx": @"Microsoft PowerPoint", @"html": @"HTML", @"png": @"slide images"}},
            };
            NSString *inExt = inp.pathExtension.lowercaseString;
            NSString *outExt = outp.pathExtension.lowercaseString;
            NSDictionary *spec = appMap[inExt];
            if (!spec) fail([NSString stringWithFormat:@"Unsupported input extension .%@", inExt], 1);
            NSString *fmt = spec[@"fmt"][outExt];
            if (!fmt) fail([NSString stringWithFormat:@"Unsupported output format .%@ for %@", outExt, spec[@"app"]], 1);

            NSString *jxa = [NSString stringWithFormat:
                @"const [appName, inp, outp, fmt] = %@; ObjC.import('Foundation'); const app = Application(appName); const wasRunning = app.running();"
                @"const canon = (p) => { try { return $.NSURL.fileURLWithPath(String(p)).URLByResolvingSymlinksInPath.URLByStandardizingPath.path.js; } catch (e) { return String(p); } };"
                @"const targetCanon = canon(inp);"
                @"if (!wasRunning) { app.launch(); }"
                @"const preIds = new Set(); let inventoryOk = true; let existingDoc = null; let hadPreDocs = false;"
                @"try { const docs = app.documents(); hadPreDocs = docs.length > 0; for (let i = 0; i < docs.length; i++) { let did = null; try { did = String(docs[i].id()); preIds.add(did); } catch (e) { inventoryOk = false; } try { const f = docs[i].file(); if (f && canon(f.toString()) === targetCanon) { existingDoc = docs[i]; } } catch (e) {} } } catch (e) { inventoryOk = false; }"
                @"const doc = existingDoc || app.open(Path(inp));"
                @"let openedByUs = false;"
                @"if (!existingDoc && inventoryOk) { try { const openedId = String(doc.id()); if (openedId && !preIds.has(openedId)) openedByUs = true; } catch (e) { openedByUs = false; } }"
                @"try { app.export(doc, { to: Path(outp), as: fmt }); } finally { if (openedByUs) { try { doc.close({ saving: 'no' }); } catch(e){} } if (!wasRunning && inventoryOk && !hadPreDocs) { try { if (app.documents().length === 0) { app.quit(); } } catch(e){} } }",
                jsonStr(@[spec[@"app"], inp, outp, fmt], NO)];
            NSTask *t = [NSTask new];
            t.executableURL = [NSURL fileURLWithPath:@"/usr/bin/osascript"];
            t.arguments = @[@"-l", @"JavaScript", @"-e", jxa];
            t.standardOutput = [NSFileHandle fileHandleWithNullDevice];
            NSPipe *errPipe = [NSPipe pipe];
            t.standardError = errPipe;
            NSError *launchErr = nil;
            if (![t launchAndReturnError:&launchErr]) {
                fail([NSString stringWithFormat:@"Failed to launch osascript: %@", launchErr.localizedDescription], 1);
            }
            // Drain stderr pipe BEFORE waitUntilExit to avoid pipe-buffer deadlock.
            NSData *ed = [errPipe.fileHandleForReading readDataToEndOfFile];
            [t waitUntilExit];
            if (t.terminationStatus != 0 || ![fm fileExistsAtPath:outp]) {
                NSString *detail = [[[NSString alloc] initWithData:ed encoding:NSUTF8StringEncoding] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"";
                if (detail.length > 0) {
                    fail([NSString stringWithFormat:@"Export failed for %@ -> %@: %@", inp, outp, detail], 1);
                }
                fail([NSString stringWithFormat:@"Export failed for %@ -> %@", inp, outp], 1);
            }
            NSDictionary *attrs = [fm attributesOfItemAtPath:outp error:nil];
            puts(jsonStr(@{@"ok": @YES, @"app": spec[@"app"], @"input": inp, @"output": outp, @"format": fmt, @"size": attrs[NSFileSize] ?: [NSNull null]}, YES).UTF8String);
            return 0;
        }

        fail([NSString stringWithFormat:@"Unknown command: %@", cmd], 1);
    }
}
