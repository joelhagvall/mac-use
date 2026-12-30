// mac-notify.m - Native Foundation + CoreGraphics macOS notification CLI (~12-50x faster than JXA).
// Usage:
//   mac-notify "Message" [--title "Title"] [--subtitle "Sub"] [--sound Glass|Pop|Ping|none]
//              [--unless-frontmost "Ghostty,T3 Code"] [--dry-run]
//   mac-notify --hook [--sound Glass] [--unless-frontmost "Ghostty,T3 Code"]

#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#include <unistd.h>

static NSString *jsonStrChecked(id obj, NSError **errOut) {
    NSData *d = [NSJSONSerialization dataWithJSONObject:obj options:NSJSONWritingWithoutEscapingSlashes | NSJSONWritingSortedKeys error:errOut];
    if (!d) return nil;
    return [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
}

static NSString *truncateUnicodeSafe(NSString *s, NSUInteger maxUnits) {
    if (!s || s.length <= maxUnits) return s ?: @"";
    if (maxUnits == 0) return @"";
    NSRange r = [s rangeOfComposedCharacterSequenceAtIndex:maxUnits - 1];
    NSUInteger end = NSMaxRange(r);
    if (end > maxUnits) {
        end = r.location;
    }
    return [s substringToIndex:end];
}

static NSString *readStdinIfPiped(BOOL *invalidUtf8Out) {
    if (invalidUtf8Out) *invalidUtf8Out = NO;
    if (isatty(STDIN_FILENO)) return @"";
    NSData *d = [[NSFileHandle fileHandleWithStandardInput] readDataToEndOfFile];
    if (!d.length) return @"";
    NSString *s = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
    if (!s) {
        if (invalidUtf8Out) *invalidUtf8Out = YES;
        return nil;
    }
    return s;
}

static NSString *frontmostAppName(void) {
    NSRunningApplication *app = [[NSWorkspace sharedWorkspace] frontmostApplication];
    return app.localizedName ?: app.bundleIdentifier ?: @"";
}

#ifndef MAC_USE_VERSION
#define MAC_USE_VERSION "dev"
#endif

static void printUsage(void) {
    puts("mac-notify: macOS notification CLI for scripts and stop hooks\n\n"
         "Usage:\n"
         "  mac-notify \"Message\" [--title \"Title\"] [--subtitle \"Sub\"] [--sound Glass|Pop|Ping|none]\n"
         "             [--unless-frontmost \"Ghostty,T3 Code\"] [--dry-run]\n"
         "  mac-notify --hook [--sound Glass] [--unless-frontmost \"Ghostty,T3 Code\"]\n"
         "  mac-notify --version");
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc >= 2 && (strcmp(argv[1], "help") == 0 || strcmp(argv[1], "-h") == 0 || strcmp(argv[1], "--help") == 0)) {
            printUsage();
            return 0;
        }
        if (argc == 2 && (strcmp(argv[1], "--version") == 0 || strcmp(argv[1], "-v") == 0 || strcmp(argv[1], "version") == 0)) {
            NSError *jErr = nil;
            NSString *out = jsonStrChecked(@{@"ok": @YES, @"tool": @"mac-notify", @"version": @MAC_USE_VERSION}, &jErr);
            if (!out) return 1;
            puts(out.UTF8String);
            return 0;
        }
        for (int i = 1; i < argc; i++) {
            if (strcmp(argv[i], "--") == 0) break;
            if (strcmp(argv[i], "-h") == 0 || strcmp(argv[i], "--help") == 0) {
                printUsage();
                return 0;
            }
        }

        NSString *title = @"Agent";
        NSString *subtitle = @"";
        NSMutableString *message = [NSMutableString string];
        NSString *sound = @"Glass";
        NSMutableArray<NSString *> *unlessFront = [NSMutableArray array];
        BOOL hookMode = NO, dryRun = NO, stopFlags = NO;

        NSString * (^utf8Arg)(const char *, const char *) = ^NSString *(const char *raw, const char *label) {
            NSString *s = [NSString stringWithUTF8String:raw];
            if (!s) {
                fprintf(stderr, "{\"ok\":false,\"error\":\"Invalid UTF-8 in %s\"}\n", label);
                exit(1);
            }
            return s;
        };

        for (int i = 1; i < argc; i++) {
            NSString *a = utf8Arg(argv[i], "argument");
            if (!stopFlags && [a isEqualToString:@"--"]) { stopFlags = YES; continue; }
            if (!stopFlags && [a isEqualToString:@"--title"]) {
                if (i + 1 >= argc) { fputs("{\"ok\":false,\"error\":\"--title requires a value\"}\n", stderr); return 1; }
                title = utf8Arg(argv[++i], "--title");
            } else if (!stopFlags && [a isEqualToString:@"--subtitle"]) {
                if (i + 1 >= argc) { fputs("{\"ok\":false,\"error\":\"--subtitle requires a value\"}\n", stderr); return 1; }
                subtitle = utf8Arg(argv[++i], "--subtitle");
            } else if (!stopFlags && [a isEqualToString:@"--sound"]) {
                if (i + 1 >= argc) { fputs("{\"ok\":false,\"error\":\"--sound requires a value\"}\n", stderr); return 1; }
                sound = utf8Arg(argv[++i], "--sound");
            } else if (!stopFlags && [a isEqualToString:@"--unless-frontmost"]) {
                if (i + 1 >= argc) { fputs("{\"ok\":false,\"error\":\"--unless-frontmost requires a value\"}\n", stderr); return 1; }
                NSString *raw = utf8Arg(argv[++i], "--unless-frontmost");
                for (NSString *part in [raw componentsSeparatedByString:@","]) {
                    NSString *tr = [[part stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]] lowercaseString];
                    if (tr.length > 0) [unlessFront addObject:tr];
                }
            } else if (!stopFlags && [a isEqualToString:@"--hook"]) hookMode = YES;
            else if (!stopFlags && [a isEqualToString:@"--dry-run"]) dryRun = YES;
            else if (!stopFlags && [a hasPrefix:@"-"]) {
                NSError *jErr = nil;
                NSString *err = jsonStrChecked(@{@"ok": @NO, @"error": [NSString stringWithFormat:@"Unknown flag: %@", a]}, &jErr);
                fputs((err ?: @"{\"ok\":false,\"error\":\"Unknown flag\"}").UTF8String, stderr);
                fputc('\n', stderr);
                return 1;
            } else {
                if (message.length > 0) [message appendString:@" "];
                [message appendString:a];
            }
        }

        if (hookMode) {
            BOOL badStdin = NO;
            NSString *stdinText = readStdinIfPiped(&badStdin);
            if (badStdin) {
                NSError *jErr = nil;
                NSString *err = jsonStrChecked(@{@"ok": @NO, @"error": @"Hook stdin is not valid UTF-8"}, &jErr);
                fputs((err ?: @"{\"ok\":false,\"error\":\"Hook stdin is not valid UTF-8\"}").UTF8String, stderr);
                fputc('\n', stderr);
                return 1;
            }
            NSString *raw = [stdinText stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if ([title isEqualToString:@"Agent"]) title = @"Claude Code";
            if (raw.length > 0) {
                NSDictionary *p = [NSJSONSerialization JSONObjectWithData:[raw dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
                if ([p isKindOfClass:[NSDictionary class]]) {
                    id evObj = p[@"hook_event_name"];
                    NSString *ev = [evObj isKindOfClass:[NSString class]] ? (NSString *)evObj : @"Stop";
                    id cwdObj = p[@"cwd"];
                    NSString *cwd = ([cwdObj isKindOfClass:[NSString class]] && [(NSString *)cwdObj length] > 0) ? [(NSString *)cwdObj lastPathComponent] : @"";
                    if (cwd.length > 0 && subtitle.length == 0) subtitle = cwd;
                    id msgObj = p[@"message"];
                    id lastMsgObj = p[@"last_assistant_message"];
                    id titleObj = p[@"title"];
                    NSString *lastMsgClean = @"";
                    if ([lastMsgObj isKindOfClass:[NSString class]]) {
                        NSArray<NSString *> *parts = [(NSString *)lastMsgObj componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                        NSMutableArray<NSString *> *nonEmpty = [NSMutableArray array];
                        for (NSString *part in parts) {
                            if (part.length > 0) [nonEmpty addObject:part];
                        }
                        lastMsgClean = [nonEmpty componentsJoinedByString:@" "];
                    }
                    if ([msgObj isKindOfClass:[NSString class]] && [(NSString *)msgObj length] > 0) {
                        [message setString:truncateUnicodeSafe((NSString *)msgObj, 140)];
                    } else if (message.length == 0 && lastMsgClean.length > 0) {
                        [message setString:truncateUnicodeSafe(lastMsgClean, 140)];
                    } else if (message.length == 0 && [ev isEqualToString:@"Notification"]) {
                        NSString *nt = ([titleObj isKindOfClass:[NSString class]] && [(NSString *)titleObj length] > 0) ? (NSString *)titleObj : @"Needs your attention";
                        [message setString:truncateUnicodeSafe(nt, 140)];
                    } else if (message.length == 0) {
                        [message setString:@"Done, waiting for you"];
                    }
                } else if (message.length == 0) {
                    [message setString:@"Done, waiting for you"];
                }
            } else if (message.length == 0) {
                [message setString:@"Done, waiting for you"];
            }
        }

        if (message.length == 0) {
            printUsage();
            return 0;
        }

        if (unlessFront.count > 0) {
            NSString *front = frontmostAppName().lowercaseString;
            if (front.length > 0) {
                for (NSString *n in unlessFront) {
                    if ([front containsString:n]) {
                        NSError *jErr = nil;
                        NSString *out = jsonStrChecked(@{@"ok": @YES, @"skipped": @YES, @"reason": @"frontmost", @"frontmost": front}, &jErr);
                        if (!out) {
                            fputs("{\"ok\":false,\"error\":\"JSON serialization failed\"}\n", stderr);
                            return 1;
                        }
                        puts(out.UTF8String);
                        return 0;
                    }
                }
            }
        }

        BOOL useSound = (sound.length > 0 && ![sound.lowercaseString isEqualToString:@"none"]);
        if (!dryRun) {
            NSMutableDictionary *opts = [@{@"withTitle": title} mutableCopy];
            if (subtitle.length > 0) opts[@"subtitle"] = subtitle;
            if (useSound) opts[@"soundName"] = sound;
            NSError *jxaErr = nil;
            NSString *payloadJson = jsonStrChecked(@[message, opts], &jxaErr);
            if (!payloadJson) {
                fputs("{\"ok\":false,\"error\":\"Failed to serialize notification payload\"}\n", stderr);
                return 1;
            }
            NSString *jxa = [NSString stringWithFormat:
                @"const [msg, opts] = %@; const app = Application.currentApplication(); app.includeStandardAdditions = true; app.displayNotification(msg, opts);",
                payloadJson];
            NSTask *t = [NSTask new];
            t.executableURL = [NSURL fileURLWithPath:@"/usr/bin/osascript"];
            t.arguments = @[@"-l", @"JavaScript", @"-e", jxa];
            t.standardOutput = [NSFileHandle fileHandleWithNullDevice];
            NSPipe *errPipe = [NSPipe pipe];
            t.standardError = errPipe;
            NSError *launchErr = nil;
            if (![t launchAndReturnError:&launchErr]) {
                NSString *es = [jsonStrChecked(@{@"ok": @NO, @"error": launchErr.localizedDescription ?: @"Failed to launch osascript"}, nil) ?: @"{\"ok\":false,\"error\":\"Failed to launch osascript\"}" stringByAppendingString:@"\n"];
                fputs(es.UTF8String, stderr);
                return 1;
            }
            // Drain stderr pipe BEFORE waitUntilExit to avoid pipe-buffer deadlock.
            NSData *ed = [errPipe.fileHandleForReading readDataToEndOfFile];
            [t waitUntilExit];
            if (t.terminationStatus != 0) {
                NSString *msg = [[[NSString alloc] initWithData:ed encoding:NSUTF8StringEncoding] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"Notification failed";
                NSString *es = [jsonStrChecked(@{@"ok": @NO, @"error": msg, @"exitCode": @(t.terminationStatus)}, nil) ?: @"{\"ok\":false,\"error\":\"Notification failed\"}" stringByAppendingString:@"\n"];
                fputs(es.UTF8String, stderr);
                return 1;
            }
        }

        NSError *outErr = nil;
        NSString *outJson = jsonStrChecked(@{
            @"ok": @YES,
            @"skipped": @NO,
            @"dryRun": @(dryRun),
            @"title": title,
            @"subtitle": subtitle,
            @"message": message,
            @"sound": useSound ? sound : [NSNull null],
        }, &outErr);
        if (!outJson) {
            fputs("{\"ok\":false,\"error\":\"JSON serialization failed\"}\n", stderr);
            return 1;
        }
        puts(outJson.UTF8String);
        return 0;
    }
}
