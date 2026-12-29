// mac-files-ctl.m - Native Foundation-only file ops (ls/read/mkdir/mv/cp), Finder tags, and headless iWork export.
// Commands: ls, read, mkdir, mv, cp, tags-get, tags-add, tags-rm, tags-edit, tags-find, export (no delete/rm).

#import <Foundation/Foundation.h>
#include <fcntl.h>
#include <sys/stat.h>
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
    puts("mac-files-ctl: background file ops (no delete), Finder tags, and headless iWork export\n\n"
         "Commands:\n"
         "  mac-files-ctl ls <dir> [--recursive] [--ext .pdf,.png] [--all] [--compact]\n"
         "  mac-files-ctl read <path> [--max-bytes N] [--compact]\n"
         "  mac-files-ctl mkdir [--compact] <dir...>\n"
         "  mac-files-ctl mv [--rename-on-conflict <suffix>] [--compact] <src...> <dst>\n"
         "  mac-files-ctl cp [--compact] <src...> <dst>\n"
         "  mac-files-ctl tags-get [--compact] <path...>\n"
         "  mac-files-ctl tags-add [--compact] <tag> <path...>\n"
         "  mac-files-ctl tags-rm [--compact] <tag> <path...>\n"
         "  mac-files-ctl tags-edit [--add <tag>]... [--rm <tag>]... [--compact] <path...>\n"
         "  mac-files-ctl tags-find <tag> <dir> [--missing]\n"
         "  mac-files-ctl export <in.numbers|pages|key> <out.pdf|csv|xlsx|docx|pptx>\n"
         "  mac-files-ctl --version");
}

static BOOL pathExistsLstat(NSString *path) {
    struct stat st;
    return lstat(path.fileSystemRepresentation, &st) == 0;
}

static BOOL volumeIsCaseSensitive(NSString *dirPath) {
    NSNumber *cs = nil;
    NSURL *u = [NSURL fileURLWithPath:dirPath];
    if ([u getResourceValue:&cs forKey:NSURLVolumeSupportsCaseSensitiveNamesKey error:nil] && cs != nil) {
        return [cs boolValue];
    }
    return NO; // macOS default APFS is case-insensitive
}

static NSString *targetKey(NSString *path, BOOL caseSensitive) {
    return caseSensitive ? path : path.lowercaseString;
}

static NSString *resolveConflictPath(NSString *dstPath, NSString *suffix, NSSet<NSString *> *reserved, BOOL caseSensitive) {
    if (!pathExistsLstat(dstPath) && ![reserved containsObject:targetKey(dstPath, caseSensitive)]) return dstPath;
    NSString *dir = dstPath.stringByDeletingLastPathComponent;
    NSString *name = dstPath.lastPathComponent;
    NSString *ext = name.pathExtension;
    NSString *base = (ext.length > 0) ? name.stringByDeletingPathExtension : name;
    for (int n = 1; n <= 999; n++) {
        NSString *candName;
        if (n == 1) {
            candName = (ext.length > 0)
                ? [NSString stringWithFormat:@"%@%@.%@", base, suffix, ext]
                : [NSString stringWithFormat:@"%@%@", base, suffix];
        } else {
            candName = (ext.length > 0)
                ? [NSString stringWithFormat:@"%@%@-%d.%@", base, suffix, n, ext]
                : [NSString stringWithFormat:@"%@%@-%d", base, suffix, n];
        }
        NSString *cand = [dir stringByAppendingPathComponent:candName];
        if (!pathExistsLstat(cand) && ![reserved containsObject:targetKey(cand, caseSensitive)]) return cand;
    }
    fail([NSString stringWithFormat:@"Could not find free conflict-renamed path for %@", dstPath], 3);
}

static size_t trimUtf8TailBytes(const uint8_t *buf, size_t n) {
    if (!buf || n == 0) return 0;
    size_t end = n, back = 0;
    while (end > 0 && back < 4 && ((buf[end - 1] & 0xC0) == 0x80)) {
        end--;
        back++;
    }
    if (end == 0) return 0;
    uint8_t lead = buf[end - 1];
    size_t need = 1;
    if ((lead & 0x80) == 0x00) need = 1;
    else if ((lead & 0xE0) == 0xC0) need = 2;
    else if ((lead & 0xF0) == 0xE0) need = 3;
    else if ((lead & 0xF8) == 0xF0) need = 4;
    else return end - 1;
    size_t have = n - (end - 1);
    return (have < need) ? (end - 1) : n;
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

        if ([cmd isEqualToString:@"ls"]) {
            NSString *dir = nil;
            BOOL recursive = NO, includeHidden = NO, compact = NO, stopFlags = NO;
            NSMutableSet<NSString *> *extFilter = nil;
            for (int i = 2; i < argc; i++) {
                if (!stopFlags && strcmp(argv[i], "--") == 0) { stopFlags = YES; continue; }
                if (!stopFlags && strcmp(argv[i], "--recursive") == 0) { recursive = YES; continue; }
                if (!stopFlags && strcmp(argv[i], "--all") == 0) { includeHidden = YES; continue; }
                if (!stopFlags && strcmp(argv[i], "--compact") == 0) { compact = YES; continue; }
                if (!stopFlags && strcmp(argv[i], "--ext") == 0) {
                    if (i + 1 >= argc) fail(@"--ext requires a comma-separated list (e.g. .pdf,.png)", 1);
                    NSString *raw = utf8Arg(argv[++i], @"--ext");
                    if (!extFilter) extFilter = [NSMutableSet set];
                    for (NSString *part in [raw componentsSeparatedByString:@","]) {
                        NSString *e = [[part stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] lowercaseString];
                        if ([e hasPrefix:@"."]) e = [e substringFromIndex:1];
                        if (e.length > 0) [extFilter addObject:e];
                    }
                    continue;
                }
                if (!stopFlags && argv[i][0] == '-' && argv[i][1] != '\0') fail([NSString stringWithFormat:@"Unknown flag: %s", argv[i]], 1);
                if (!dir) dir = expandPath(argv[i]);
                else fail([NSString stringWithFormat:@"Unexpected argument: %s", argv[i]], 1);
            }
            if (!dir) fail(@"Usage: mac-files-ctl ls <dir> [--recursive] [--ext .pdf,.png] [--all] [--compact]", 1);
            BOOL isDir = NO;
            if (![fm fileExistsAtPath:dir isDirectory:&isDir] || !isDir) {
                fail([NSString stringWithFormat:@"Directory not found: %@", dir], 2);
            }
            NSArray<NSURLResourceKey> *keys = @[NSURLIsDirectoryKey, NSURLIsRegularFileKey, NSURLIsSymbolicLinkKey, NSURLFileSizeKey];
            NSDirectoryEnumerationOptions opts = includeHidden ? 0 : NSDirectoryEnumerationSkipsHiddenFiles;
            NSMutableArray<NSURL *> *urls = [NSMutableArray array];
            if (recursive) {
                NSDirectoryEnumerator *en = [fm enumeratorAtURL:[NSURL fileURLWithPath:dir] includingPropertiesForKeys:keys options:opts errorHandler:nil];
                for (NSURL *u in en) [urls addObject:u];
            } else {
                NSError *err = nil;
                NSArray<NSURL *> *items = [fm contentsOfDirectoryAtURL:[NSURL fileURLWithPath:dir] includingPropertiesForKeys:keys options:opts error:&err];
                if (!items) fail([NSString stringWithFormat:@"Failed to list %@: %@", dir, err.localizedDescription], 2);
                [urls addObjectsFromArray:items];
            }
            [urls sortUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) {
                return [a.path localizedCaseInsensitiveCompare:b.path];
            }];
            char rpBuf[PATH_MAX];
            NSString *resolvedDir = (realpath(dir.fileSystemRepresentation, rpBuf) != NULL)
                ? [NSString stringWithUTF8String:rpBuf]
                : ([[NSURL fileURLWithPath:dir] URLByResolvingSymlinksInPath].path ?: dir);
            NSString *dirPrefix = [resolvedDir hasSuffix:@"/"] ? resolvedDir : [resolvedDir stringByAppendingString:@"/"];
            NSString *rawDirPrefix = [dir hasSuffix:@"/"] ? dir : [dir stringByAppendingString:@"/"];
            NSMutableArray<NSDictionary *> *entries = [NSMutableArray array];
            for (NSURL *u in urls) {
                NSNumber *isD = nil, *isSym = nil, *sz = nil;
                [u getResourceValue:&isD forKey:NSURLIsDirectoryKey error:nil];
                [u getResourceValue:&isSym forKey:NSURLIsSymbolicLinkKey error:nil];
                [u getResourceValue:&sz forKey:NSURLFileSizeKey error:nil];
                NSString *type = [isSym boolValue] ? @"symlink" : ([isD boolValue] ? @"dir" : @"file");
                NSString *fullPath = u.path ?: @"";
                NSString *name = u.lastPathComponent ?: @"";
                NSString *relPath = [fullPath hasPrefix:dirPrefix] ? [fullPath substringFromIndex:dirPrefix.length]
                                  : ([fullPath hasPrefix:rawDirPrefix] ? [fullPath substringFromIndex:rawDirPrefix.length] : name);
                NSString *ext = [type isEqualToString:@"dir"] ? @"" : (name.pathExtension.lowercaseString ?: @"");
                if (extFilter && ([type isEqualToString:@"dir"] || ![extFilter containsObject:ext])) continue;
                [entries addObject:@{
                    @"name": name,
                    @"relPath": relPath,
                    @"path": fullPath,
                    @"type": type,
                    @"ext": ext,
                    @"size": sz ?: @0
                }];
            }
            if (compact) {
                for (NSDictionary *e in entries) {
                    // C9/G8: Print relative path under --recursive so files in different subdirectories stay distinguishable.
                    NSString *nm = (recursive ? e[@"relPath"] : e[@"name"]) ?: @"";
                    NSString *tp = e[@"type"] ?: @"file";
                    long long s = [e[@"size"] longLongValue];
                    printf("%s\t%s\t%lld\n", nm.UTF8String, tp.UTF8String, s);
                }
                if (entries.count == 0) puts("(empty)");
            } else {
                puts(jsonStr(@{@"ok": @YES, @"dir": dir, @"count": @(entries.count), @"entries": entries}, YES).UTF8String);
            }
            return 0;
        }

        if ([cmd isEqualToString:@"read"]) {
            NSString *path = nil;
            long long maxBytes = 262144;
            BOOL compact = NO, stopFlags = NO;
            for (int i = 2; i < argc; i++) {
                if (!stopFlags && strcmp(argv[i], "--") == 0) { stopFlags = YES; continue; }
                if (!stopFlags && strcmp(argv[i], "--compact") == 0) { compact = YES; continue; }
                if (!stopFlags && strcmp(argv[i], "--max-bytes") == 0) {
                    if (i + 1 >= argc) fail(@"--max-bytes requires an integer", 1);
                    char *endp = NULL;
                    long long v = strtoll(argv[++i], &endp, 10);
                    if (!endp || *endp != '\0' || v < 1 || v > 4 * 1024 * 1024) {
                        fail(@"--max-bytes must be between 1 and 4194304", 1);
                    }
                    maxBytes = v;
                    continue;
                }
                if (!stopFlags && argv[i][0] == '-' && argv[i][1] != '\0') fail([NSString stringWithFormat:@"Unknown flag: %s", argv[i]], 1);
                if (!path) path = expandPath(argv[i]);
                else fail([NSString stringWithFormat:@"Unexpected argument: %s", argv[i]], 1);
            }
            if (!path) fail(@"Usage: mac-files-ctl read <path> [--max-bytes N] [--compact]", 1);
            int fd = open(path.fileSystemRepresentation, O_RDONLY | O_NONBLOCK);
            if (fd < 0) fail([NSString stringWithFormat:@"Cannot open %@: %s", path, strerror(errno)], 2);
            struct stat st;
            if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) {
                close(fd);
                fail([NSString stringWithFormat:@"Not a regular file: %@", path], 1);
            }
            int flags = fcntl(fd, F_GETFL, 0);
            if (flags >= 0) (void)fcntl(fd, F_SETFL, flags & ~O_NONBLOCK);
            size_t cap = (size_t)maxBytes + 1;
            uint8_t *buf = (uint8_t *)malloc(cap);
            if (!buf) { close(fd); fail(@"Out of memory", 1); }
            size_t got = 0;
            while (got < cap) {
                ssize_t r = read(fd, buf + got, cap - got);
                if (r > 0) got += (size_t)r;
                else if (r == 0) break;
                else if (errno == EINTR) continue;
                else { free(buf); close(fd); fail([NSString stringWithFormat:@"Read error on %@: %s", path, strerror(errno)], 2); }
            }
            close(fd);
            BOOL truncated = (got > (size_t)maxBytes);
            size_t useLen = truncated ? trimUtf8TailBytes(buf, (size_t)maxBytes) : got;
            NSString *text = [[NSString alloc] initWithBytes:buf length:useLen encoding:NSUTF8StringEncoding];
            if (!text) {
                text = [[NSString alloc] initWithBytes:buf length:useLen encoding:NSISOLatin1StringEncoding] ?: @"";
            }
            free(buf);
            if (compact) {
                // C8/G9: Write exact byte length (never stop at embedded NUL) and emit truncation notice to stderr.
                NSData *outBytes = [text dataUsingEncoding:NSUTF8StringEncoding];
                if (outBytes.length > 0) {
                    fwrite(outBytes.bytes, 1, outBytes.length, stdout);
                    const uint8_t *bp = (const uint8_t *)outBytes.bytes;
                    if (bp[outBytes.length - 1] != '\n') fputc('\n', stdout);
                }
                if (truncated) {
                    fprintf(stderr, "[truncated at %zu bytes; pass --max-bytes N to read more]\n", useLen);
                }
            } else {
                puts(jsonStr(@{@"ok": @YES, @"path": path, @"bytes": @(useLen), @"truncated": @(truncated), @"content": text}, YES).UTF8String);
            }
            return 0;
        }

        if ([cmd isEqualToString:@"mkdir"]) {
            NSMutableArray<NSString *> *dirs = [NSMutableArray array];
            BOOL compact = NO, stopFlags = NO;
            for (int i = 2; i < argc; i++) {
                if (!stopFlags && strcmp(argv[i], "--") == 0) { stopFlags = YES; continue; }
                if (!stopFlags && strcmp(argv[i], "--compact") == 0) { compact = YES; continue; }
                if (!stopFlags && argv[i][0] == '-' && argv[i][1] != '\0') fail([NSString stringWithFormat:@"Unknown flag: %s", argv[i]], 1);
                [dirs addObject:expandPath(argv[i])];
            }
            if (dirs.count == 0) fail(@"Usage: mac-files-ctl mkdir [--compact] <dir...>", 1);
            for (NSString *d in dirs) {
                NSError *err = nil;
                if (![fm createDirectoryAtPath:d withIntermediateDirectories:YES attributes:nil error:&err]) {
                    fail([NSString stringWithFormat:@"Failed to create directory %@: %@", d, err.localizedDescription], 2);
                }
            }
            if (compact) {
                printf("ok created=%lu\n", (unsigned long)dirs.count);
            } else {
                puts(jsonStr(@{@"ok": @YES, @"created": dirs}, YES).UTF8String);
            }
            return 0;
        }

        if ([cmd isEqualToString:@"mv"] || [cmd isEqualToString:@"cp"]) {
            BOOL isMove = [cmd isEqualToString:@"mv"];
            BOOL compact = NO, stopFlags = NO;
            NSString *conflictSuffix = nil;
            NSMutableArray<NSString *> *pos = [NSMutableArray array];
            for (int i = 2; i < argc; i++) {
                if (!stopFlags && strcmp(argv[i], "--") == 0) { stopFlags = YES; continue; }
                if (!stopFlags && strcmp(argv[i], "--compact") == 0) { compact = YES; continue; }
                if (isMove && !stopFlags && strcmp(argv[i], "--rename-on-conflict") == 0) {
                    if (i + 1 >= argc) fail(@"--rename-on-conflict requires a suffix (e.g. -new)", 1);
                    NSString *sfx = utf8Arg(argv[++i], @"--rename-on-conflict");
                    if (sfx.length == 0 || [sfx containsString:@"/"] || [sfx rangeOfCharacterFromSet:[NSCharacterSet newlineCharacterSet]].location != NSNotFound) {
                        fail(@"Invalid --rename-on-conflict suffix", 1);
                    }
                    conflictSuffix = sfx;
                    continue;
                }
                if (!stopFlags && argv[i][0] == '-' && argv[i][1] != '\0') fail([NSString stringWithFormat:@"Unknown flag: %s", argv[i]], 1);
                [pos addObject:expandPath(argv[i])];
            }
            if (pos.count < 2) {
                fail(isMove
                     ? @"Usage: mac-files-ctl mv [--rename-on-conflict <suffix>] [--compact] <src...> <dst>"
                     : @"Usage: mac-files-ctl cp [--compact] <src...> <dst>", 1);
            }
            NSString *dst = pos.lastObject;
            NSArray<NSString *> *srcs = [pos subarrayWithRange:NSMakeRange(0, pos.count - 1)];
            BOOL dstIsDir = NO;
            BOOL dstExists = [fm fileExistsAtPath:dst isDirectory:&dstIsDir];
            if (srcs.count > 1 && (!dstExists || !dstIsDir)) {
                fail([NSString stringWithFormat:@"Destination must be an existing directory when passing multiple sources: %@", dst], 1);
            }
            for (NSString *s in srcs) {
                if (!pathExistsLstat(s)) fail([NSString stringWithFormat:@"Source not found: %@", s], 2);
            }
            // C10/G12: Pre-validate all destination targets (matching volume case-sensitivity) BEFORE moving anything.
            NSString *volCheckDir = (dstExists && dstIsDir) ? dst : dst.stringByDeletingLastPathComponent;
            BOOL caseSensitive = volumeIsCaseSensitive(volCheckDir);
            NSMutableSet<NSString *> *plannedTargets = [NSMutableSet set];
            NSMutableArray<NSDictionary *> *plan = [NSMutableArray array];
            for (NSString *src in srcs) {
                NSString *target = (dstExists && dstIsDir) ? [dst stringByAppendingPathComponent:src.lastPathComponent] : dst;
                BOOL renamed = NO;
                if (pathExistsLstat(target) || [plannedTargets containsObject:targetKey(target, caseSensitive)]) {
                    if (conflictSuffix) {
                        NSString *orig = target;
                        target = resolveConflictPath(target, conflictSuffix, plannedTargets, caseSensitive);
                        renamed = ![target isEqualToString:orig];
                    } else {
                        fail([NSString stringWithFormat:@"FILE_EXISTS: destination already exists: %@", target], 3);
                    }
                }
                [plannedTargets addObject:targetKey(target, caseSensitive)];
                [plan addObject:@{@"from": src, @"to": target, @"renamed": @(renamed)}];
            }
            NSMutableArray<NSDictionary *> *results = [NSMutableArray array];
            for (NSDictionary *step in plan) {
                NSString *src = step[@"from"];
                NSString *target = step[@"to"];
                NSError *err = nil;
                BOOL ok = isMove
                    ? [fm moveItemAtPath:src toPath:target error:&err]
                    : [fm copyItemAtPath:src toPath:target error:&err];
                if (!ok) {
                    NSString *errJson = [jsonStr(@{
                        @"ok": @NO,
                        @"error": [NSString stringWithFormat:@"%@ failed (%@ -> %@): %@", cmd, src, target, err.localizedDescription],
                        @"completed": results
                    }, NO) stringByAppendingString:@"\n"];
                    fputs(errJson.UTF8String, stderr);
                    return 2;
                }
                [results addObject:step];
            }
            if (compact) {
                for (NSDictionary *r in results) {
                    NSString *f = [(NSString *)r[@"from"] lastPathComponent];
                    NSString *t = r[@"to"];
                    printf("%s -> %s%s\n", f.UTF8String, t.UTF8String, [r[@"renamed"] boolValue] ? " [renamed]" : "");
                }
            } else {
                puts(jsonStr(@{@"ok": @YES, @"op": cmd, @"count": @(results.count), @"items": results}, YES).UTF8String);
            }
            return 0;
        }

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
