// mac-apps-ctl.m - Native zero-dependency background macOS app bridge (Notes, Reminders, Calendar, Mail drafts).
// Focus-free (0 focus switches, 0 cursor moves): never calls activate(), never deletes user data, never sends mail.
// All user data is passed via stdin-pipe JSON to static JXA scripts (immune to ARG_MAX and injection).

#import <EventKit/EventKit.h>
#import <Foundation/Foundation.h>
#include <ctype.h>
#include <sqlite3.h>
#include <unistd.h>

#ifndef MAC_USE_VERSION
#define MAC_USE_VERSION "dev"
#endif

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

// C12/G7: Distinguish real CLI flags (--word, -h) from markdown bullets ("- milk\n...") and rules ("---").
static BOOL isFlagToken(const char *s) {
    if (!s || s[0] != '-' || s[1] == '\0') return NO;
    if (strchr(s, ' ') != NULL || strchr(s, '\n') != NULL || strchr(s, '\r') != NULL) return NO;
    if (s[1] == '-') return isalpha((unsigned char)s[2]);
    return isalpha((unsigned char)s[1]);
}

static NSString *readStdinUtf8(void) {
    NSFileHandle *inH = [NSFileHandle fileHandleWithStandardInput];
    NSData *d = [inH readDataToEndOfFile];
    if (!d) return @"";
    if (d.length > 4 * 1024 * 1024) fail(@"Stdin payload exceeds 4 MiB limit", 1);
    NSString *s = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
    if (!s) fail(@"Stdin is not valid UTF-8", 1);
    return s;
}

// C5/G2: Read implicit piped stdin when payload arg is omitted, rejecting empty implicit stdin so missing args still fail.
static NSString *readImplicitStdinOrFail(NSString *usageMsg) {
    if (isatty(STDIN_FILENO)) fail(usageMsg, 1);
    NSString *s = readStdinUtf8();
    if (s.length == 0) fail(usageMsg, 1);
    return s;
}

static NSString *htmlEscape(NSString *s) {
    if (!s) return @"";
    NSMutableString *out = [s mutableCopy];
    [out replaceOccurrencesOfString:@"&" withString:@"&amp;" options:0 range:NSMakeRange(0, out.length)];
    [out replaceOccurrencesOfString:@"<" withString:@"&lt;" options:0 range:NSMakeRange(0, out.length)];
    [out replaceOccurrencesOfString:@">" withString:@"&gt;" options:0 range:NSMakeRange(0, out.length)];
    [out replaceOccurrencesOfString:@"\"" withString:@"&quot;" options:0 range:NSMakeRange(0, out.length)];
    return out;
}

static NSString *noteHtmlFromTitleAndBody(NSString *title, NSString *body) {
    NSMutableString *html = [NSMutableString stringWithFormat:@"<div>%@</div>", htmlEscape(title)];
    NSString *norm = [[body stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"]
                      stringByReplacingOccurrencesOfString:@"\r" withString:@"\n"];
    NSArray<NSString *> *lines = [norm componentsSeparatedByString:@"\n"];
    for (NSString *ln in lines) {
        if (ln.length == 0) [html appendString:@"<div><br></div>"];
        else [html appendFormat:@"<div>%@</div>", htmlEscape(ln)];
    }
    return html;
}

// Parse local dates: ISO-8601 ("2026-12-30T15:00", "2026-12-30 15:00:00"),
// or relative ("today 15:00", "tomorrow 15:00", "tomorrow 3:00 PM").
static NSDate *parseLocalDateSpec(NSString *raw) {
    NSString *s = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (s.length == 0) return nil;

    NSString *low = s.lowercaseString;
    NSInteger dayOffset = NSNotFound;
    NSString *timePart = nil;
    if ([low hasPrefix:@"today "]) {
        dayOffset = 0;
        timePart = [[s substringFromIndex:6] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    } else if ([low hasPrefix:@"tomorrow "]) {
        dayOffset = 1;
        timePart = [[s substringFromIndex:9] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    }
    if (dayOffset != NSNotFound && timePart.length > 0) {
        NSCalendar *cal = [NSCalendar currentCalendar];
        NSDate *base = [cal dateByAddingUnit:NSCalendarUnitDay value:dayOffset toDate:[NSDate date] options:0];
        NSDateComponents *dc = [cal components:(NSCalendarUnitYear | NSCalendarUnitMonth | NSCalendarUnitDay) fromDate:base];
        NSArray<NSString *> *fmts = @[@"HH:mm:ss", @"HH:mm", @"h:mm:ss a", @"h:mm a", @"h a", @"H:mm"];
        NSDateFormatter *df = [NSDateFormatter new];
        df.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        df.timeZone = [NSTimeZone localTimeZone];
        for (NSString *f in fmts) {
            df.dateFormat = f;
            NSDate *td = [df dateFromString:timePart];
            if (td) {
                NSDateComponents *tc = [cal components:(NSCalendarUnitHour | NSCalendarUnitMinute | NSCalendarUnitSecond) fromDate:td];
                dc.hour = tc.hour;
                dc.minute = tc.minute;
                dc.second = tc.second;
                return [cal dateFromComponents:dc];
            }
        }
        return nil;
    }

    NSISO8601DateFormatter *iso = [NSISO8601DateFormatter new];
    iso.formatOptions = NSISO8601DateFormatWithInternetDateTime | NSISO8601DateFormatWithFractionalSeconds;
    NSDate *d = [iso dateFromString:s];
    if (d) return d;
    iso.formatOptions = NSISO8601DateFormatWithInternetDateTime;
    d = [iso dateFromString:s];
    if (d) return d;

    NSArray<NSString *> *fmts = @[
        @"yyyy-MM-dd'T'HH:mm:ss",
        @"yyyy-MM-dd'T'HH:mm",
        @"yyyy-MM-dd HH:mm:ss",
        @"yyyy-MM-dd HH:mm",
        @"yyyy-MM-dd h:mm a",
    ];
    NSDateFormatter *df = [NSDateFormatter new];
    df.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    df.timeZone = [NSTimeZone localTimeZone];
    for (NSString *f in fmts) {
        df.dateFormat = f;
        d = [df dateFromString:s];
        if (d) return d;
    }
    return nil;
}

// G10: Pass JSON payload over stdin pipe (never argv) so 4 MiB payloads never hit ARG_MAX or leak into ps.
static NSDictionary *runJxaJson(NSString *script, NSDictionary *payload) {
    NSData *argData = [[jsonStr(payload ?: @{}, NO) stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
    NSString *wrapped = [@"ObjC.import('Foundation');"
                         "function _readPayload(){var d=$.NSFileHandle.fileHandleWithStandardInput.readDataToEndOfFile;"
                         "return JSON.parse(ObjC.unwrap($.NSString.alloc.initWithDataEncoding(d,$.NSUTF8StringEncoding)));}"
                         stringByAppendingString:script];
    NSTask *t = [NSTask new];
    t.executableURL = [NSURL fileURLWithPath:@"/usr/bin/osascript"];
    t.arguments = @[@"-l", @"JavaScript", @"-e", wrapped];
    NSPipe *inP = [NSPipe pipe];
    NSPipe *outP = [NSPipe pipe];
    NSPipe *errP = [NSPipe pipe];
    t.standardInput = inP;
    t.standardOutput = outP;
    t.standardError = errP;
    NSError *launchErr = nil;
    if (![t launchAndReturnError:&launchErr]) {
        fail([NSString stringWithFormat:@"Failed to launch osascript: %@", launchErr.localizedDescription], 2);
    }
    // Write stdin and drain stdout+stderr concurrently so large payloads cannot deadlock.
    dispatch_semaphore_t inSem = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @try {
            if (argData.length > 0) [inP.fileHandleForWriting writeData:argData];
        } @catch (NSException *ex) { (void)ex; }
        [inP.fileHandleForWriting closeFile];
        dispatch_semaphore_signal(inSem);
    });
    __block NSData *errData = nil;
    dispatch_semaphore_t errSem = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        errData = [errP.fileHandleForReading readDataToEndOfFile];
        dispatch_semaphore_signal(errSem);
    });
    NSData *outData = [outP.fileHandleForReading readDataToEndOfFile];
    dispatch_semaphore_wait(inSem, DISPATCH_TIME_FOREVER);
    dispatch_semaphore_wait(errSem, DISPATCH_TIME_FOREVER);
    [t waitUntilExit];

    NSString *outStr = [[[NSString alloc] initWithData:outData encoding:NSUTF8StringEncoding]
                        stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"";
    NSString *errStr = [[[NSString alloc] initWithData:(errData ?: [NSData data]) encoding:NSUTF8StringEncoding]
                        stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"";
    if (t.terminationStatus != 0) {
        NSString *msg = errStr.length > 0 ? errStr : (outStr.length > 0 ? outStr : @"AppleEvent bridge failed");
        fail(msg, 2);
    }
    if (outStr.length == 0) fail(@"Empty response from AppleEvent bridge", 2);
    NSData *jd = [outStr dataUsingEncoding:NSUTF8StringEncoding];
    NSError *jErr = nil;
    id parsed = [NSJSONSerialization JSONObjectWithData:jd options:0 error:&jErr];
    if (![parsed isKindOfClass:[NSDictionary class]]) {
        fail([NSString stringWithFormat:@"Invalid JSON from AppleEvent bridge: %@", jErr.localizedDescription ?: outStr], 2);
    }
    NSDictionary *res = (NSDictionary *)parsed;
    if ([res[@"ok"] isEqual:@NO]) {
        NSString *e = [res[@"error"] isKindOfClass:[NSString class]] ? res[@"error"] : @"Operation failed";
        int code = [res[@"code"] isKindOfClass:[NSNumber class]] ? [res[@"code"] intValue] : 3;
        fail(e, code);
    }
    return res;
}

static void printUsage(void) {
    puts("mac-apps-ctl: focus-free native macOS app bridge (Notes, Reminders, Calendar, Mail drafts; no delete/send)\n\n"
         "Commands:\n"
         "  mac-apps-ctl notes list [--query <substr>] [--limit N] [--compact]\n"
         "  mac-apps-ctl notes get <title> [--folder <name>] [--compact]\n"
         "  mac-apps-ctl notes create <title> [<body|->] [--folder <name>] [--compact]\n"
         "  mac-apps-ctl notes edit <title> [--folder <name>] [--body <text|->] [--replace <old> --with <new>]...\n"
         "                                  [--remove-line <text>]... [--append-to-line <match> --suffix <text>]...\n"
         "                                  [--append-line <text>]... [--compact]  (refuses attachments/lists/styled bodies unless --body)\n"
         "  mac-apps-ctl reminders lists [--compact]\n"
         "  mac-apps-ctl reminders list [--list <name>] [--include-completed] [--compact]\n"
         "  mac-apps-ctl reminders create <title> [--list <name>] [--create-list] [--notes <text>] [--compact]\n"
         "  mac-apps-ctl reminders create-many [<json-array|->] [--list <name>] [--create-list] [--compact]\n"
         "  mac-apps-ctl calendar lists [--compact]\n"
         "  mac-apps-ctl calendar events [--calendar <name>] [--days N] [--compact]  (EventKit/SQLite fast path, JXA fallback)\n"
         "  mac-apps-ctl calendar create <title> --calendar <name> --start <ISO|tomorrow 15:00>\n"
         "                                       [--end <ISO|tomorrow 15:30> | --duration <min>] [--create-calendar] [--notes <text>] [--compact]\n"
         "  mac-apps-ctl mail draft --to <addr> --subject <subj> [--body <text|->] [--cc <addr>] [--compact]\n"
         "  mac-apps-ctl --version");
}

// ------------------------------------------------------------------ JXA static scripts (no interpolation!)

static NSString *const kJxaNotesList = @
"function run() {"
"  var p = _readPayload();"
"  var app = Application('Notes');"
"  var q = (p.query || '').toLowerCase();"
"  var lim = p.limit || 50;"
"  var names = app.notes.name();"
"  var out = [];"
"  for (var i = 0; i < names.length && out.length < lim; i++) {"
"    var nm = String(names[i] || '');"
"    if (!q || nm.toLowerCase().indexOf(q) !== -1) out.push(nm);"
"  }"
"  return JSON.stringify({ok: true, count: out.length, notes: out});"
"}";

static NSString *const kJxaNotesGet = @
"function run() {"
"  var p = _readPayload();"
"  var app = Application('Notes');"
"  var container = app;"
"  if (p.folder) {"
"    var fs = app.folders.whose({name: p.folder})();"
"    if (!fs || fs.length === 0) return JSON.stringify({ok: false, code: 3, error: 'Notes folder not found: ' + p.folder});"
"    if (fs.length > 1) return JSON.stringify({ok: false, code: 3, error: 'AMBIGUOUS_FOLDER: ' + fs.length + ' folders share name ' + JSON.stringify(p.folder)});"
"    container = fs[0];"
"  }"
"  var matches = container.notes.whose({name: p.title})();"
"  if (!matches || matches.length === 0) return JSON.stringify({ok: false, code: 3, error: 'Note not found: ' + p.title});"
"  var n = matches[0];"
"  var html = String(n.body() || '');"
"  var plain = String(n.plaintext() || '');"
"  var lines = plain.replace(/\\r\\n/g, '\\n').replace(/\\r/g, '\\n').split('\\n');"
"  return JSON.stringify({ok: true, title: String(n.name() || ''), matchCount: matches.length, lines: lines, plaintext: plain, html: html});"
"}";

static NSString *const kJxaNotesCreate = @
"function run() {"
"  var p = _readPayload();"
"  var app = Application('Notes');"
"  var note = app.Note({body: p.html});"
"  if (p.folder) {"
"    var fs = app.folders.whose({name: p.folder})();"
"    if (!fs || fs.length === 0) return JSON.stringify({ok: false, code: 3, error: 'Notes folder not found: ' + p.folder});"
"    if (fs.length > 1) return JSON.stringify({ok: false, code: 3, error: 'AMBIGUOUS_FOLDER: ' + fs.length + ' folders share name ' + JSON.stringify(p.folder)});"
"    fs[0].notes.push(note);"
"  } else {"
"    app.defaultAccount().defaultFolder().notes.push(note);"
"  }"
"  return JSON.stringify({ok: true, title: p.title, created: true});"
"}";

// C1/C16/G1/C2/C3/G3/G4/C13: Folder & note ambiguity guards, attachment + checklist refusal BEFORE any body write
// (including --append-line), strict plain-HTML allowlist on body after preserving original title block, exact list-prefix
// priority on --remove-line, per-op hit tracking, and skip write on zero net change.
static NSString *const kJxaNotesEdit = @
"function run() {"
"  var p = _readPayload();"
"  var app = Application('Notes');"
"  var container = app;"
"  if (p.folder) {"
"    var fs = app.folders.whose({name: p.folder})();"
"    if (!fs || fs.length === 0) return JSON.stringify({ok: false, code: 3, error: 'Notes folder not found: ' + p.folder});"
"    if (fs.length > 1) return JSON.stringify({ok: false, code: 3, error: 'AMBIGUOUS_FOLDER: ' + fs.length + ' folders share name ' + JSON.stringify(p.folder)});"
"    container = fs[0];"
"  }"
"  var matches = container.notes.whose({name: p.title})();"
"  if (!matches || matches.length === 0) return JSON.stringify({ok: false, code: 3, error: 'Note not found: ' + p.title});"
"  if (matches.length > 1) return JSON.stringify({ok: false, code: 3, error: 'AMBIGUOUS_NOTE: ' + matches.length + ' notes share title ' + JSON.stringify(p.title) + '; pass --folder <name>'});"
"  var n = matches[0];"
"  if (p.fullHtml !== null && p.fullHtml !== undefined) {"
"    n.body = p.fullHtml;"
"    return JSON.stringify({ok: true, title: p.title, updated: true, removed: 0, modified: 1, lines: String(n.plaintext() || '').split('\\n')});"
"  }"
"  var esc = function(s) { return String(s).replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;').replace(/\"/g,'&quot;'); };"
"  var curHtml = String(n.body() || '');"
"  var hasAttachments = true;"
"  try { hasAttachments = (n.attachments().length > 0); } catch (e) { hasAttachments = true; }"
"  if (hasAttachments || /<ul\\b/i.test(curHtml)) {"
"    return JSON.stringify({ok: false, code: 3, error: 'RICH_NOTE_UNSUPPORTED: note contains attachments or checklists/lists that Apple Notes HTML body writes cannot preserve safely'});"
"  }"
"  var remList = p.removeLines || [];"
"  var appTo = p.appendToLines || [];"
"  var reps = p.replaces || [];"
"  var extras = p.appendLines || [];"
"  if (remList.length === 0 && appTo.length === 0 && reps.length === 0 && extras.length > 0) {"
"    var flatExtras = [];"
"    for (var ei = 0; ei < extras.length; ei++) {"
"      var parts = String(extras[ei]).replace(/\\r\\n/g,'\\n').replace(/\\r/g,'\\n').split('\\n');"
"      for (var pi = 0; pi < parts.length; pi++) flatExtras.push(parts[pi]);"
"    }"
"    var extraHtml = flatExtras.map(function(l) { return l.length === 0 ? '<div><br></div>' : ('<div>' + esc(l) + '</div>'); }).join('');"
"    n.body = curHtml + extraHtml;"
"    return JSON.stringify({ok: true, title: p.title, updated: true, removed: 0, modified: flatExtras.length, lines: String(n.plaintext() || '').replace(/\\r\\n/g,'\\n').split('\\n')});"
"  }"
"  var mTitle = curHtml.match(/^\\s*(<div\\b[^>]*>[\\s\\S]*?<\\/div>|<h[1-6]\\b[^>]*>[\\s\\S]*?<\\/h[1-6]>)/i);"
"  var origTitleBlock = mTitle ? mTitle[1] : null;"
"  var restHtml = mTitle ? curHtml.slice(mTitle[0].length) : curHtml;"
"  var plainOnlyCheck = restHtml.replace(/<\\/?(div|p)\\s*>/gi, '').replace(/<br\\s*\\/?>/gi, '');"
"  if (/<[^>]+>/.test(plainOnlyCheck)) {"
"    return JSON.stringify({ok: false, code: 3, error: 'RICH_NOTE_UNSUPPORTED: note body contains styled HTML or rich elements; refusing lossy line edit (pass --body to replace explicitly)'});"
"  }"
"  var stripBullet = function(s) { return String(s).trim().replace(/^([-*\\u2022]\\s+|\\d+[.)]\\s+)/, '').trim().toLowerCase(); };"
"  var plain = String(n.plaintext() || '').replace(/\\r\\n/g, '\\n').replace(/\\r/g, '\\n');"
"  var lines = plain.split('\\n');"
"  if (lines.length === 0) lines = [p.title];"
"  if (origTitleBlock) {"
"    var tbText = origTitleBlock.replace(/<br\\s*\\/?>/gi, '\\n').replace(/<[^>]+>/g, '').replace(/&nbsp;/gi, ' ').replace(/&amp;/g, '&').replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&quot;/g, '\"').trim();"
"    if (tbText.indexOf('\\n') !== -1 || tbText !== String(lines[0] || '').trim()) {"
"      return JSON.stringify({ok: false, code: 3, error: 'RICH_NOTE_UNSUPPORTED: multi-line or non-matching title block cannot be safely line-edited (pass --body to replace explicitly)'});"
"    }"
"  }"
"  var bodyLines = lines.slice(1);"
"  var removed = 0, modified = 0;"
"  var dropIdx = {};"
"  for (var r = 0; r < remList.length; r++) {"
"    var rawWant = String(remList[r]).trim().toLowerCase();"
"    var normWant = stripBullet(remList[r]);"
"    var exactHits = [];"
"    for (var i = 0; i < bodyLines.length; i++) {"
"      if (dropIdx[i]) continue;"
"      if (bodyLines[i].trim().toLowerCase() === rawWant) exactHits.push(i);"
"    }"
"    if (exactHits.length === 0 && normWant === rawWant) {"
"      for (var i = 0; i < bodyLines.length; i++) {"
"        if (dropIdx[i]) continue;"
"        if (stripBullet(bodyLines[i]) === normWant) exactHits.push(i);"
"      }"
"      if (exactHits.length > 1) {"
"        return JSON.stringify({ok: false, code: 3, error: 'AMBIGUOUS_MATCH: --remove-line matched ' + exactHits.length + ' prefixed lines for ' + String(remList[r]) + '; include the exact list prefix'});"
"      }"
"    }"
"    if (exactHits.length === 0) {"
"      return JSON.stringify({ok: false, code: 3, error: 'NO_MATCH: --remove-line did not match any full line: ' + String(remList[r])});"
"    }"
"    for (var h = 0; h < exactHits.length; h++) { dropIdx[exactHits[h]] = true; removed++; }"
"  }"
"  var nextBody = [];"
"  for (var i = 0; i < bodyLines.length; i++) { if (!dropIdx[i]) nextBody.push(bodyLines[i]); }"
"  for (var j = 0; j < reps.length; j++) {"
"    var oldS = String(reps[j].old || '');"
"    var newS = String(reps[j].with || '');"
"    var hits = 0;"
"    for (var i = 0; i < nextBody.length; i++) {"
"      if (oldS && nextBody[i].indexOf(oldS) !== -1) {"
"        var repl = nextBody[i].split(oldS).join(newS);"
"        hits++;"
"        if (repl !== nextBody[i]) { nextBody[i] = repl; modified++; }"
"      }"
"    }"
"    if (hits === 0) return JSON.stringify({ok: false, code: 3, error: 'NO_MATCH: --replace target not found in note body: ' + oldS});"
"  }"
"  for (var k = 0; k < appTo.length; k++) {"
"    var mRaw = String(appTo[k].match || '').trim().toLowerCase();"
"    var mWant = stripBullet(appTo[k].match || '');"
"    var sfx = String(appTo[k].suffix || '');"
"    var targets = [];"
"    for (var i = 0; i < nextBody.length; i++) {"
"      if (nextBody[i].trim().toLowerCase() === mRaw) targets.push(i);"
"    }"
"    if (targets.length === 0 && mWant === mRaw) {"
"      for (var i = 0; i < nextBody.length; i++) {"
"        if (stripBullet(nextBody[i]) === mWant) targets.push(i);"
"      }"
"      if (targets.length > 1) return JSON.stringify({ok: false, code: 3, error: 'AMBIGUOUS_MATCH: --append-to-line matched ' + targets.length + ' prefixed lines for ' + String(appTo[k].match) + '; include the exact list prefix'});"
"    }"
"    if (targets.length === 0 && mWant === mRaw) {"
"      for (var i = 0; i < nextBody.length; i++) {"
"        if (mRaw && nextBody[i].toLowerCase().indexOf(mRaw) !== -1) targets.push(i);"
"      }"
"      if (targets.length > 1) return JSON.stringify({ok: false, code: 3, error: 'AMBIGUOUS_MATCH: --append-to-line matched ' + targets.length + ' lines for ' + String(appTo[k].match)});"
"    }"
"    if (targets.length === 0) return JSON.stringify({ok: false, code: 3, error: 'NO_MATCH: --append-to-line did not match any line: ' + String(appTo[k].match)});"
"    for (var t = 0; t < targets.length; t++) {"
"      var idx = targets[t];"
"      if (sfx && nextBody[idx].slice(-sfx.length) !== sfx) { nextBody[idx] = nextBody[idx] + sfx; modified++; }"
"    }"
"  }"
"  for (var e = 0; e < extras.length; e++) { nextBody.push(String(extras[e])); modified++; }"
"  var flatBody = [];"
"  for (var bi = 0; bi < nextBody.length; bi++) {"
"    var bp = String(nextBody[bi]).replace(/\\r\\n/g,'\\n').replace(/\\r/g,'\\n').split('\\n');"
"    for (var pi = 0; pi < bp.length; pi++) flatBody.push(bp[pi]);"
"  }"
"  var nextLines = [lines[0]].concat(flatBody);"
"  if (removed === 0 && modified === 0) {"
"    return JSON.stringify({ok: true, title: p.title, updated: false, removed: 0, modified: 0, lines: nextLines});"
"  }"
"  var titleHtml = origTitleBlock || ('<div>' + esc(lines[0]) + '</div>');"
"  var bodyHtml = flatBody.map(function(l) { return l.length === 0 ? '<div><br></div>' : ('<div>' + esc(l) + '</div>'); }).join('');"
"  n.body = titleHtml + bodyHtml;"
"  return JSON.stringify({ok: true, title: p.title, updated: true, removed: removed, modified: modified, lines: nextLines});"
"}";

static NSString *const kJxaRemindersLists = @
"function run() {"
"  var app = Application('Reminders');"
"  var names = app.lists.name();"
"  var out = [];"
"  for (var i = 0; i < names.length; i++) out.push(String(names[i] || ''));"
"  return JSON.stringify({ok: true, count: out.length, lists: out});"
"}";

static NSString *const kJxaRemindersList = @
"function run() {"
"  var p = _readPayload();"
"  var app = Application('Reminders');"
"  var container = app;"
"  if (p.list) {"
"    var ls = app.lists.whose({name: p.list})();"
"    if (!ls || ls.length === 0) return JSON.stringify({ok: false, code: 3, error: 'Reminders list not found: ' + p.list});"
"    container = ls[0];"
"  }"
"  var rems = p.includeCompleted ? container.reminders : container.reminders.whose({completed: false});"
"  var names = rems.name();"
"  var comps = rems.completed();"
"  var out = [];"
"  for (var i = 0; i < names.length; i++) {"
"    out.push({name: String(names[i] || ''), completed: Boolean(comps[i])});"
"  }"
"  return JSON.stringify({ok: true, count: out.length, reminders: out});"
"}";

static NSString *const kJxaRemindersCreate = @
"function run() {"
"  var p = _readPayload();"
"  var app = Application('Reminders');"
"  var targetList = null;"
"  if (p.list) {"
"    var ls = app.lists.whose({name: p.list})();"
"    if (ls && ls.length > 0) {"
"      targetList = ls[0];"
"    } else if (p.createList) {"
"      var nl = app.List({name: p.list});"
"      app.lists.push(nl);"
"      ls = app.lists.whose({name: p.list})();"
"      targetList = (ls && ls.length > 0) ? ls[0] : nl;"
"    } else {"
"      return JSON.stringify({ok: false, code: 3, error: 'Reminders list not found (pass --create-list to create): ' + p.list});"
"    }"
"  } else {"
"    targetList = app.defaultList();"
"  }"
"  var created = [];"
"  var items = p.items || [];"
"  for (var i = 0; i < items.length; i++) {"
"    var it = items[i];"
"    var props = {name: String(it.title)};"
"    if (it.notes) props.body = String(it.notes);"
"    var r = app.Reminder(props);"
"    targetList.reminders.push(r);"
"    created.push(String(it.title));"
"  }"
"  return JSON.stringify({ok: true, list: String(targetList.name() || ''), count: created.length, created: created});"
"}";

static NSString *const kJxaCalendarLists = @
"function run() {"
"  var app = Application('Calendar');"
"  var names = app.calendars.name();"
"  var out = [];"
"  for (var i = 0; i < names.length; i++) out.push(String(names[i] || ''));"
"  return JSON.stringify({ok: true, count: out.length, calendars: out});"
"}";

// C6/C7: Bulk-read startDate/endDate/summary arrays (3 AppleEvents per calendar instead of 3*N) and mark recurringExpanded:false.
static NSString *const kJxaCalendarEvents = @
"function run() {"
"  var p = _readPayload();"
"  var app = Application('Calendar');"
"  var cals = p.calendar ? app.calendars.whose({name: p.calendar})() : app.calendars();"
"  if (p.calendar && (!cals || cals.length === 0)) return JSON.stringify({ok: false, code: 3, error: 'Calendar not found: ' + p.calendar});"
"  var fromMs = p.fromMs, toMs = p.toMs;"
"  var out = [];"
"  for (var c = 0; c < cals.length; c++) {"
"    var cname = String(cals[c].name() || '');"
"    var sds = cals[c].events.startDate();"
"    var eds = cals[c].events.endDate();"
"    var sums = cals[c].events.summary();"
"    for (var i = 0; i < sds.length; i++) {"
"      var sd = sds[i];"
"      if (!sd) continue;"
"      var ms = sd.getTime();"
"      var ed = eds[i];"
"      var ems = ed ? ed.getTime() : ms;"
"      if (ems > fromMs && ms <= toMs) {"
"        out.push({calendar: cname, title: String(sums[i] || ''), start: sd.toISOString(), end: ed ? ed.toISOString() : ''});"
"      }"
"    }"
"  }"
"  return JSON.stringify({ok: true, count: out.length, recurringExpanded: false, events: out});"
"}";

static NSString *const kJxaCalendarCreate = @
"function run() {"
"  var p = _readPayload();"
"  var app = Application('Calendar');"
"  var cs = app.calendars.whose({name: p.calendar})();"
"  var cal = null;"
"  if (cs && cs.length > 0) {"
"    cal = cs[0];"
"  } else if (p.createCalendar) {"
"    var nc = app.Calendar({name: p.calendar});"
"    app.calendars.push(nc);"
"    cs = app.calendars.whose({name: p.calendar})();"
"    cal = (cs && cs.length > 0) ? cs[0] : nc;"
"  } else {"
"    return JSON.stringify({ok: false, code: 3, error: 'Calendar not found (pass --create-calendar to create): ' + p.calendar});"
"  }"
"  var props = {summary: String(p.title), startDate: new Date(p.startMs), endDate: new Date(p.endMs)};"
"  if (p.notes) props.description = String(p.notes);"
"  var ev = app.Event(props);"
"  cal.events.push(ev);"
"  return JSON.stringify({ok: true, calendar: String(cal.name() || ''), title: String(p.title), start: new Date(p.startMs).toISOString(), end: new Date(p.endMs).toISOString()});"
"}";

static NSString *const kJxaMailDraft = @
"function run() {"
"  var p = _readPayload();"
"  var app = Application('Mail');"
"  var msg = app.OutgoingMessage({subject: String(p.subject), content: String(p.body), visible: false}).make();"
"  for (var i = 0; i < p.to.length; i++) {"
"    msg.toRecipients.push(app.Recipient({address: String(p.to[i])}));"
"  }"
"  for (var j = 0; j < p.cc.length; j++) {"
"    msg.ccRecipients.push(app.Recipient({address: String(p.cc[j])}));"
"  }"
"  msg.save();"
"  return JSON.stringify({ok: true, saved: true, sent: false, subject: String(p.subject), to: p.to});"
"}";

static NSString *iso8601UtcFromMs(double epochMs) {
    static NSDateFormatter *df = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        df = [NSDateFormatter new];
        df.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        df.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
        df.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss.SSS'Z'";
    });
    return [df stringFromDate:[NSDate dateWithTimeIntervalSince1970:epochMs / 1000.0]] ?: @"";
}

static double cfSecToEpochMs(double cfSec, BOOL isFloating) {
    static const double kCfEpoch = 978307200.0;
    if (!isFloating) return (cfSec + kCfEpoch) * 1000.0;
    NSDate *utcWall = [NSDate dateWithTimeIntervalSince1970:cfSec + kCfEpoch];
    NSCalendar *utcCal = [[NSCalendar alloc] initWithCalendarIdentifier:NSCalendarIdentifierGregorian];
    utcCal.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
    NSDateComponents *dc = [utcCal components:(NSCalendarUnitYear | NSCalendarUnitMonth | NSCalendarUnitDay |
                                               NSCalendarUnitHour | NSCalendarUnitMinute | NSCalendarUnitSecond)
                                     fromDate:utcWall];
    NSCalendar *locCal = [[NSCalendar alloc] initWithCalendarIdentifier:NSCalendarIdentifierGregorian];
    locCal.timeZone = [NSTimeZone localTimeZone];
    NSDate *localDate = [locCal dateFromComponents:dc];
    return localDate ? ([localDate timeIntervalSince1970] * 1000.0) : ((cfSec + kCfEpoch) * 1000.0);
}

static NSDictionary *tryCalendarEventsEventKit(NSString *calName, double fromMs, double toMs, BOOL *notFoundOut) {
    if (notFoundOut) *notFoundOut = NO;
    const char *dbOverride = getenv("MAC_APPS_CALENDAR_DB");
    if (dbOverride && *dbOverride) return nil;
    if ([EKEventStore authorizationStatusForEntityType:EKEntityTypeEvent] != EKAuthorizationStatusFullAccess) {
        return nil;
    }
    EKEventStore *store = [[EKEventStore alloc] init];
    NSArray<EKCalendar *> *targetCals = nil;
    if (calName.length > 0) {
        NSMutableArray<EKCalendar *> *matched = [NSMutableArray array];
        for (EKCalendar *c in [store calendarsForEntityType:EKEntityTypeEvent]) {
            if ([c.title isEqualToString:calName]) [matched addObject:c];
        }
        if (matched.count == 0) {
            if (notFoundOut) *notFoundOut = YES;
            return nil;
        }
        targetCals = matched;
    }
    NSDate *fromDate = [NSDate dateWithTimeIntervalSince1970:fromMs / 1000.0];
    NSDate *toDate = [NSDate dateWithTimeIntervalSince1970:toMs / 1000.0];
    NSPredicate *pred = [store predicateForEventsWithStartDate:fromDate endDate:toDate calendars:targetCals];
    NSArray<EKEvent *> *ekEvents = [store eventsMatchingPredicate:pred] ?: @[];
    NSArray<EKEvent *> *sorted = [ekEvents sortedArrayUsingComparator:^NSComparisonResult(EKEvent *a, EKEvent *b) {
        NSComparisonResult r = [a.startDate compare:b.startDate];
        if (r != NSOrderedSame) return r;
        return [(a.title ?: @"") compare:(b.title ?: @"")];
    }];
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:sorted.count];
    for (EKEvent *e in sorted) {
        double sms = floor([e.startDate timeIntervalSince1970] * 1000.0);
        double ems = e.endDate ? floor([e.endDate timeIntervalSince1970] * 1000.0) : sms;
        if (ems > fromMs && sms <= toMs) {
            [out addObject:@{
                @"calendar": e.calendar.title ?: @"",
                @"title": e.title ?: @"",
                @"start": iso8601UtcFromMs(sms),
                @"end": e.endDate ? iso8601UtcFromMs(ems) : @"",
            }];
        }
    }
    return @{@"ok": @YES, @"count": @(out.count), @"recurringExpanded": @YES, @"backend": @"eventkit", @"events": out};
}

static NSDictionary *tryCalendarEventsSqlite(NSString *calName, double fromMs, double toMs, BOOL *notFoundOut) {
    if (notFoundOut) *notFoundOut = NO;
    const char *envPath = getenv("MAC_APPS_CALENDAR_DB");
    BOOL isOverride = (envPath && *envPath);
    NSString *dbPath = isOverride
        ? utf8Arg(envPath, @"MAC_APPS_CALENDAR_DB")
        : [@"~/Library/Group Containers/group.com.apple.calendar/Calendar.sqlitedb" stringByExpandingTildeInPath];
    sqlite3 *db = NULL;
    if (sqlite3_open_v2(dbPath.UTF8String, &db, SQLITE_OPEN_READONLY, NULL) != SQLITE_OK) {
        if (db) sqlite3_close(db);
        return nil;
    }
    sqlite3_busy_timeout(db, 1000);

    if (calName.length > 0) {
        sqlite3_stmt *cst = NULL;
        const char *csql = "SELECT 1 FROM Calendar c JOIN Store st ON st.ROWID = c.store_id "
                           "WHERE COALESCE(st.disabled, 0) = 0 AND c.title = ? LIMIT 1";
        if (sqlite3_prepare_v2(db, csql, -1, &cst, NULL) != SQLITE_OK) {
            sqlite3_close(db);
            return nil;
        }
        sqlite3_bind_text(cst, 1, calName.UTF8String, -1, SQLITE_TRANSIENT);
        BOOL exists = (sqlite3_step(cst) == SQLITE_ROW);
        sqlite3_finalize(cst);
        if (!exists) {
            sqlite3_close(db);
            if (isOverride && notFoundOut) *notFoundOut = YES;
            return nil;
        }
    }

    static const double kCfEpoch = 978307200.0;
    double padSec = 50400.0; // +/- 14h for timezone / floating-date boundary safety
    double fromCf = (fromMs / 1000.0) - kCfEpoch - padSec;
    double toCf = (toMs / 1000.0) - kCfEpoch + padSec;

    NSMutableDictionary<NSString *, NSDictionary *> *dedup = [NSMutableDictionary dictionary];

    // 1. Base events from CalendarItem (covers newly created events and non-cached future events).
    NSString *itemSql = calName.length > 0
        ? @"SELECT i.ROWID, COALESCE(c.title, ''), COALESCE(i.summary, ''), i.start_date, i.end_date, COALESCE(i.start_tz, ''), COALESCE(i.all_day, 0) "
           "FROM CalendarItem i JOIN Calendar c ON c.ROWID = i.calendar_id JOIN Store st ON st.ROWID = c.store_id "
           "WHERE i.entity_type = 2 AND COALESCE(st.disabled, 0) = 0 AND c.title = ? "
           "AND i.start_date IS NOT NULL AND COALESCE(i.end_date, i.start_date) > ? AND i.start_date <= ?"
        : @"SELECT i.ROWID, COALESCE(c.title, ''), COALESCE(i.summary, ''), i.start_date, i.end_date, COALESCE(i.start_tz, ''), COALESCE(i.all_day, 0) "
           "FROM CalendarItem i JOIN Calendar c ON c.ROWID = i.calendar_id JOIN Store st ON st.ROWID = c.store_id "
           "WHERE i.entity_type = 2 AND COALESCE(st.disabled, 0) = 0 AND COALESCE(st.type, 0) != 6 "
           "AND i.start_date IS NOT NULL AND COALESCE(i.end_date, i.start_date) > ? AND i.start_date <= ?";
    sqlite3_stmt *st = NULL;
    if (sqlite3_prepare_v2(db, itemSql.UTF8String, -1, &st, NULL) != SQLITE_OK) {
        sqlite3_close(db);
        return nil;
    }
    int bi = 1;
    if (calName.length > 0) sqlite3_bind_text(st, bi++, calName.UTF8String, -1, SQLITE_TRANSIENT);
    sqlite3_bind_double(st, bi++, fromCf);
    sqlite3_bind_double(st, bi++, toCf);
    while (sqlite3_step(st) == SQLITE_ROW) {
        long long evId = sqlite3_column_int64(st, 0);
        const char *cRaw = (const char *)sqlite3_column_text(st, 1);
        const char *tRaw = (const char *)sqlite3_column_text(st, 2);
        double sd = sqlite3_column_double(st, 3);
        BOOL hasEnd = (sqlite3_column_type(st, 4) != SQLITE_NULL);
        double ed = hasEnd ? sqlite3_column_double(st, 4) : sd;
        const char *tzRaw = (const char *)sqlite3_column_text(st, 5);
        int allDay = sqlite3_column_int(st, 6);
        BOOL isFloating = (allDay != 0) || (tzRaw && strcmp(tzRaw, "_float") == 0);
        double sms = floor(cfSecToEpochMs(sd, isFloating));
        double ems = floor(cfSecToEpochMs(ed, isFloating));
        if (ems > fromMs && sms <= toMs) {
            NSString *k = [NSString stringWithFormat:@"%lld:%.0f", evId, sms];
            dedup[k] = @{
                @"_sms": @(sms),
                @"calendar": cRaw ? [NSString stringWithUTF8String:cRaw] : @"",
                @"title": tRaw ? [NSString stringWithUTF8String:tRaw] : @"",
                @"start": iso8601UtcFromMs(sms),
                @"end": hasEnd ? iso8601UtcFromMs(ems) : @"",
            };
        }
    }
    sqlite3_finalize(st);

    // 2. Best-effort merge from OccurrenceCache (captures expanded recurring occurrences cached by Calendar.app).
    // OccurrenceCache stores real UTC epoch instants already adjusted for local all-day boundaries.
    NSString *occSql = calName.length > 0
        ? @"SELECT DISTINCT oc.event_id, COALESCE(c.title, ''), COALESCE(i.summary, ''), oc.occurrence_start_date, oc.occurrence_end_date "
           "FROM OccurrenceCache oc JOIN CalendarItem i ON i.ROWID = oc.event_id "
           "JOIN Calendar c ON c.ROWID = oc.calendar_id JOIN Store st ON st.ROWID = c.store_id "
           "WHERE i.entity_type = 2 AND COALESCE(st.disabled, 0) = 0 AND c.title = ? "
           "AND oc.occurrence_start_date IS NOT NULL AND COALESCE(oc.occurrence_end_date, oc.occurrence_start_date) > ? AND oc.occurrence_start_date <= ?"
        : @"SELECT DISTINCT oc.event_id, COALESCE(c.title, ''), COALESCE(i.summary, ''), oc.occurrence_start_date, oc.occurrence_end_date "
           "FROM OccurrenceCache oc JOIN CalendarItem i ON i.ROWID = oc.event_id "
           "JOIN Calendar c ON c.ROWID = oc.calendar_id JOIN Store st ON st.ROWID = c.store_id "
           "WHERE i.entity_type = 2 AND COALESCE(st.disabled, 0) = 0 AND COALESCE(st.type, 0) != 6 "
           "AND oc.occurrence_start_date IS NOT NULL AND COALESCE(oc.occurrence_end_date, oc.occurrence_start_date) > ? AND oc.occurrence_start_date <= ?";
    sqlite3_stmt *ost = NULL;
    if (sqlite3_prepare_v2(db, occSql.UTF8String, -1, &ost, NULL) == SQLITE_OK) {
        int obi = 1;
        if (calName.length > 0) sqlite3_bind_text(ost, obi++, calName.UTF8String, -1, SQLITE_TRANSIENT);
        sqlite3_bind_double(ost, obi++, fromCf);
        sqlite3_bind_double(ost, obi++, toCf);
        while (sqlite3_step(ost) == SQLITE_ROW) {
            long long evId = sqlite3_column_int64(ost, 0);
            const char *cRaw = (const char *)sqlite3_column_text(ost, 1);
            const char *tRaw = (const char *)sqlite3_column_text(ost, 2);
            double sd = sqlite3_column_double(ost, 3);
            BOOL hasEnd = (sqlite3_column_type(ost, 4) != SQLITE_NULL);
            double ed = hasEnd ? sqlite3_column_double(ost, 4) : sd;
            double sms = floor(cfSecToEpochMs(sd, NO));
            double ems = floor(cfSecToEpochMs(ed, NO));
            if (ems > fromMs && sms <= toMs) {
                NSString *k = [NSString stringWithFormat:@"%lld:%.0f", evId, sms];
                if (!dedup[k]) {
                    dedup[k] = @{
                        @"_sms": @(sms),
                        @"calendar": cRaw ? [NSString stringWithUTF8String:cRaw] : @"",
                        @"title": tRaw ? [NSString stringWithUTF8String:tRaw] : @"",
                        @"start": iso8601UtcFromMs(sms),
                        @"end": hasEnd ? iso8601UtcFromMs(ems) : @"",
                    };
                }
            }
        }
        sqlite3_finalize(ost);
    }

    sqlite3_close(db);

    NSArray<NSDictionary *> *sorted = [dedup.allValues sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSComparisonResult r = [(NSNumber *)a[@"_sms"] compare:(NSNumber *)b[@"_sms"]];
        if (r != NSOrderedSame) return r;
        r = [(NSString *)a[@"calendar"] compare:(NSString *)b[@"calendar"]];
        if (r != NSOrderedSame) return r;
        return [(NSString *)a[@"title"] compare:(NSString *)b[@"title"]];
    }];
    NSMutableArray *events = [NSMutableArray arrayWithCapacity:sorted.count];
    for (NSDictionary *row in sorted) {
        [events addObject:@{
            @"calendar": row[@"calendar"],
            @"title": row[@"title"],
            @"start": row[@"start"],
            @"end": row[@"end"],
        }];
    }
    return @{@"ok": @YES, @"count": @(events.count), @"recurringExpanded": @NO, @"backend": @"sqlite", @"events": events};
}

// ------------------------------------------------------------------ CLI entry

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
        NSString *domain = utf8Arg(argv[1], @"Command");
        if ([domain isEqualToString:@"help"]) { printUsage(); return 0; }
        if ([domain isEqualToString:@"--version"] || [domain isEqualToString:@"-v"] || [domain isEqualToString:@"version"]) {
            if (argc > 2) fail([NSString stringWithFormat:@"Unknown argument: %s", argv[2]], 1);
            puts(jsonStr(@{@"ok": @YES, @"tool": @"mac-apps-ctl", @"version": @MAC_USE_VERSION}, YES).UTF8String);
            return 0;
        }
        if (argc < 3) fail([NSString stringWithFormat:@"Missing subcommand for '%@' (run mac-apps-ctl --help)", domain], 1);
        NSString *sub = utf8Arg(argv[2], @"Subcommand");

        // ---------------------------------------------------------- NOTES
        if ([domain isEqualToString:@"notes"]) {
            if ([sub isEqualToString:@"list"]) {
                NSString *query = @"";
                long long limit = 50;
                BOOL compact = NO, stopFlags = NO;
                for (int i = 3; i < argc; i++) {
                    if (!stopFlags && strcmp(argv[i], "--") == 0) { stopFlags = YES; continue; }
                    if (!stopFlags && strcmp(argv[i], "--compact") == 0) { compact = YES; continue; }
                    if (!stopFlags && strcmp(argv[i], "--query") == 0) {
                        if (i + 1 >= argc) fail(@"--query requires a string", 1);
                        query = utf8Arg(argv[++i], @"--query");
                        continue;
                    }
                    if (!stopFlags && strcmp(argv[i], "--limit") == 0) {
                        if (i + 1 >= argc) fail(@"--limit requires an integer", 1);
                        char *ep = NULL;
                        long long v = strtoll(argv[++i], &ep, 10);
                        if (!ep || *ep != '\0' || v < 1 || v > 500) fail(@"--limit must be 1..500", 1);
                        limit = v;
                        continue;
                    }
                    fail([NSString stringWithFormat:@"Unknown argument for notes list: %s", argv[i]], 1);
                }
                NSDictionary *res = runJxaJson(kJxaNotesList, @{@"query": query, @"limit": @(limit)});
                if (compact) {
                    NSArray *ns = res[@"notes"];
                    for (NSString *n in ns) puts(n.UTF8String);
                    if (ns.count == 0) puts("(none)");
                } else {
                    puts(jsonStr(res, YES).UTF8String);
                }
                return 0;
            }
            if ([sub isEqualToString:@"get"]) {
                NSString *title = nil, *folder = nil;
                BOOL compact = NO, stopFlags = NO;
                for (int i = 3; i < argc; i++) {
                    if (!stopFlags && strcmp(argv[i], "--") == 0) { stopFlags = YES; continue; }
                    if (!stopFlags && strcmp(argv[i], "--compact") == 0) { compact = YES; continue; }
                    if (!stopFlags && strcmp(argv[i], "--folder") == 0) {
                        if (i + 1 >= argc) fail(@"--folder requires a name", 1);
                        folder = utf8Arg(argv[++i], @"--folder");
                        continue;
                    }
                    if (!stopFlags && isFlagToken(argv[i])) fail([NSString stringWithFormat:@"Unknown flag: %s", argv[i]], 1);
                    if (!title) title = utf8Arg(argv[i], @"title");
                    else fail([NSString stringWithFormat:@"Unexpected argument: %s", argv[i]], 1);
                }
                if (!title || title.length == 0) fail(@"Usage: mac-apps-ctl notes get <title> [--folder <name>] [--compact]", 1);
                NSMutableDictionary *p = [@{@"title": title} mutableCopy];
                if (folder.length > 0) p[@"folder"] = folder;
                NSDictionary *res = runJxaJson(kJxaNotesGet, p);
                if (compact) {
                    NSString *pt = res[@"plaintext"] ?: @"";
                    puts(pt.UTF8String);
                } else {
                    puts(jsonStr(res, YES).UTF8String);
                }
                return 0;
            }
            if ([sub isEqualToString:@"create"]) {
                NSString *title = nil, *body = nil, *folder = nil;
                BOOL compact = NO, stopFlags = NO;
                for (int i = 3; i < argc; i++) {
                    if (!stopFlags && strcmp(argv[i], "--") == 0) { stopFlags = YES; continue; }
                    if (!stopFlags && strcmp(argv[i], "--compact") == 0) { compact = YES; continue; }
                    if (!stopFlags && strcmp(argv[i], "--folder") == 0) {
                        if (i + 1 >= argc) fail(@"--folder requires a name", 1);
                        folder = utf8Arg(argv[++i], @"--folder");
                        continue;
                    }
                    if (!stopFlags && isFlagToken(argv[i])) fail([NSString stringWithFormat:@"Unknown flag: %s", argv[i]], 1);
                    if (!title) title = utf8Arg(argv[i], @"title");
                    else if (!body) body = utf8Arg(argv[i], @"body");
                    else fail([NSString stringWithFormat:@"Unexpected argument: %s", argv[i]], 1);
                }
                if (!title || title.length == 0) fail(@"Usage: mac-apps-ctl notes create <title> [<body|->] [--folder <name>] [--compact]", 1);
                if (!body) body = readImplicitStdinOrFail(@"Usage: mac-apps-ctl notes create <title> [<body|->] [--folder <name>] [--compact]");
                else if ([body isEqualToString:@"-"]) body = readStdinUtf8();
                NSString *html = noteHtmlFromTitleAndBody(title, body);
                NSMutableDictionary *payload = [@{@"title": title, @"html": html} mutableCopy];
                if (folder.length > 0) payload[@"folder"] = folder;
                NSDictionary *res = runJxaJson(kJxaNotesCreate, payload);
                if (compact) printf("ok note created: %s\n", title.UTF8String);
                else puts(jsonStr(res, YES).UTF8String);
                return 0;
            }
            if ([sub isEqualToString:@"edit"]) {
                NSString *title = nil, *body = nil, *folder = nil;
                NSMutableArray<NSString *> *removeLines = [NSMutableArray array];
                NSMutableArray<NSString *> *appendLines = [NSMutableArray array];
                NSMutableArray<NSDictionary *> *appendToLines = [NSMutableArray array];
                NSMutableArray<NSDictionary *> *replaces = [NSMutableArray array];
                BOOL compact = NO, stopFlags = NO;
                for (int i = 3; i < argc; i++) {
                    if (!stopFlags && strcmp(argv[i], "--") == 0) { stopFlags = YES; continue; }
                    if (!stopFlags && strcmp(argv[i], "--compact") == 0) { compact = YES; continue; }
                    if (!stopFlags && strcmp(argv[i], "--folder") == 0) {
                        if (i + 1 >= argc) fail(@"--folder requires a name", 1);
                        folder = utf8Arg(argv[++i], @"--folder");
                        continue;
                    }
                    if (!stopFlags && strcmp(argv[i], "--body") == 0) {
                        if (i + 1 >= argc) fail(@"--body requires text or '-'", 1);
                        body = utf8Arg(argv[++i], @"--body");
                        continue;
                    }
                    if (!stopFlags && strcmp(argv[i], "--remove-line") == 0) {
                        if (i + 1 >= argc) fail(@"--remove-line requires text", 1);
                        NSString *rm = utf8Arg(argv[++i], @"--remove-line");
                        if (rm.length == 0) fail(@"--remove-line cannot be empty", 1);
                        [removeLines addObject:rm];
                        continue;
                    }
                    if (!stopFlags && strcmp(argv[i], "--append-line") == 0) {
                        if (i + 1 >= argc) fail(@"--append-line requires text", 1);
                        [appendLines addObject:utf8Arg(argv[++i], @"--append-line")];
                        continue;
                    }
                    if (!stopFlags && strcmp(argv[i], "--append-to-line") == 0) {
                        if (i + 3 >= argc || strcmp(argv[i + 2], "--suffix") != 0) {
                            fail(@"--append-to-line <match> must be followed by --suffix <text>", 1);
                        }
                        NSString *m = utf8Arg(argv[i + 1], @"--append-to-line");
                        NSString *sfx = utf8Arg(argv[i + 3], @"--suffix");
                        if (m.length == 0) fail(@"--append-to-line match cannot be empty", 1);
                        [appendToLines addObject:@{@"match": m, @"suffix": sfx}];
                        i += 3;
                        continue;
                    }
                    if (!stopFlags && strcmp(argv[i], "--replace") == 0) {
                        if (i + 3 >= argc || strcmp(argv[i + 2], "--with") != 0) {
                            fail(@"--replace <old> must be followed by --with <new>", 1);
                        }
                        NSString *oldS = utf8Arg(argv[i + 1], @"--replace");
                        NSString *newS = utf8Arg(argv[i + 3], @"--with");
                        if (oldS.length == 0) fail(@"--replace target cannot be empty", 1);
                        [replaces addObject:@{@"old": oldS, @"with": newS}];
                        i += 3;
                        continue;
                    }
                    if (!stopFlags && isFlagToken(argv[i])) fail([NSString stringWithFormat:@"Unknown flag: %s", argv[i]], 1);
                    if (!title) title = utf8Arg(argv[i], @"title");
                    else fail([NSString stringWithFormat:@"Unexpected argument: %s", argv[i]], 1);
                }
                if (!title || title.length == 0) fail(@"Usage: mac-apps-ctl notes edit <title> [--folder <name>] [--body <text|->] [--remove-line ...] [--append-to-line <m> --suffix <s>] [--replace <old> --with <new>] [--append-line ...]", 1);
                BOOL hasLineEdits = (removeLines.count > 0 || appendToLines.count > 0 || replaces.count > 0 || appendLines.count > 0);
                if (!body && !hasLineEdits) {
                    fail(@"notes edit requires at least one edit flag (--body, --remove-line, --append-to-line, --replace, or --append-line)", 1);
                }
                // G6: Never silently ignore line-edit flags when --body is passed.
                if (body && hasLineEdits) {
                    fail(@"Cannot combine --body with line-edit flags (--remove-line, --append-to-line, --replace, --append-line)", 1);
                }
                NSMutableDictionary *payload = [@{
                    @"title": title,
                    @"removeLines": removeLines,
                    @"appendToLines": appendToLines,
                    @"replaces": replaces,
                    @"appendLines": appendLines
                } mutableCopy];
                if (folder.length > 0) payload[@"folder"] = folder;
                if (body) {
                    NSString *b = [body isEqualToString:@"-"] ? readStdinUtf8() : body;
                    payload[@"fullHtml"] = noteHtmlFromTitleAndBody(title, b);
                }
                NSDictionary *res = runJxaJson(kJxaNotesEdit, payload);
                if (compact) {
                    printf("ok note edited: %s (removed=%d modified=%d)\n",
                           title.UTF8String, [res[@"removed"] intValue], [res[@"modified"] intValue]);
                } else {
                    puts(jsonStr(res, YES).UTF8String);
                }
                return 0;
            }
            fail([NSString stringWithFormat:@"Unsupported notes subcommand '%@' (supported: list, get, create, edit)", sub], 1);
        }

        // ---------------------------------------------------------- REMINDERS
        if ([domain isEqualToString:@"reminders"]) {
            if ([sub isEqualToString:@"lists"]) {
                BOOL compact = NO;
                for (int i = 3; i < argc; i++) {
                    if (strcmp(argv[i], "--compact") == 0) compact = YES;
                    else fail([NSString stringWithFormat:@"Unknown argument: %s", argv[i]], 1);
                }
                NSDictionary *res = runJxaJson(kJxaRemindersLists, @{});
                if (compact) {
                    for (NSString *l in (NSArray *)res[@"lists"]) puts(l.UTF8String);
                } else puts(jsonStr(res, YES).UTF8String);
                return 0;
            }
            if ([sub isEqualToString:@"list"]) {
                NSString *listName = nil;
                BOOL includeCompleted = NO, compact = NO, stopFlags = NO;
                for (int i = 3; i < argc; i++) {
                    if (!stopFlags && strcmp(argv[i], "--") == 0) { stopFlags = YES; continue; }
                    if (!stopFlags && strcmp(argv[i], "--compact") == 0) { compact = YES; continue; }
                    if (!stopFlags && strcmp(argv[i], "--include-completed") == 0) { includeCompleted = YES; continue; }
                    if (!stopFlags && strcmp(argv[i], "--list") == 0) {
                        if (i + 1 >= argc) fail(@"--list requires a list name", 1);
                        listName = utf8Arg(argv[++i], @"--list");
                        continue;
                    }
                    fail([NSString stringWithFormat:@"Unknown argument: %s", argv[i]], 1);
                }
                NSMutableDictionary *p = [@{@"includeCompleted": @(includeCompleted)} mutableCopy];
                if (listName.length > 0) p[@"list"] = listName;
                NSDictionary *res = runJxaJson(kJxaRemindersList, p);
                if (compact) {
                    NSArray *rems = res[@"reminders"];
                    for (NSDictionary *r in rems) {
                        printf("[%s] %s\n", [r[@"completed"] boolValue] ? "x" : " ", [(NSString *)r[@"name"] UTF8String]);
                    }
                    if (rems.count == 0) puts("(none)");
                } else puts(jsonStr(res, YES).UTF8String);
                return 0;
            }
            if ([sub isEqualToString:@"create"]) {
                NSString *title = nil, *listName = nil, *notes = nil;
                BOOL createList = NO, compact = NO, stopFlags = NO;
                for (int i = 3; i < argc; i++) {
                    if (!stopFlags && strcmp(argv[i], "--") == 0) { stopFlags = YES; continue; }
                    if (!stopFlags && strcmp(argv[i], "--compact") == 0) { compact = YES; continue; }
                    if (!stopFlags && strcmp(argv[i], "--create-list") == 0) { createList = YES; continue; }
                    if (!stopFlags && strcmp(argv[i], "--list") == 0) {
                        if (i + 1 >= argc) fail(@"--list requires a name", 1);
                        listName = utf8Arg(argv[++i], @"--list");
                        continue;
                    }
                    if (!stopFlags && strcmp(argv[i], "--notes") == 0) {
                        if (i + 1 >= argc) fail(@"--notes requires text", 1);
                        notes = utf8Arg(argv[++i], @"--notes");
                        continue;
                    }
                    if (!stopFlags && isFlagToken(argv[i])) fail([NSString stringWithFormat:@"Unknown flag: %s", argv[i]], 1);
                    if (!title) title = utf8Arg(argv[i], @"title");
                    else fail([NSString stringWithFormat:@"Unexpected argument: %s", argv[i]], 1);
                }
                if (!title || title.length == 0) fail(@"Usage: mac-apps-ctl reminders create <title> [--list <name>] [--create-list] [--notes <text>] [--compact]", 1);
                NSMutableDictionary *item = [@{@"title": title} mutableCopy];
                if (notes.length > 0) item[@"notes"] = notes;
                NSMutableDictionary *p = [@{@"items": @[item], @"createList": @(createList)} mutableCopy];
                if (listName.length > 0) p[@"list"] = listName;
                NSDictionary *res = runJxaJson(kJxaRemindersCreate, p);
                if (compact) printf("ok reminder created: %s\n", title.UTF8String);
                else puts(jsonStr(res, YES).UTF8String);
                return 0;
            }
            if ([sub isEqualToString:@"create-many"]) {
                NSString *rawJson = nil, *listName = nil;
                BOOL createList = NO, compact = NO, stopFlags = NO;
                for (int i = 3; i < argc; i++) {
                    if (!stopFlags && strcmp(argv[i], "--") == 0) { stopFlags = YES; continue; }
                    if (!stopFlags && strcmp(argv[i], "--compact") == 0) { compact = YES; continue; }
                    if (!stopFlags && strcmp(argv[i], "--create-list") == 0) { createList = YES; continue; }
                    if (!stopFlags && strcmp(argv[i], "--list") == 0) {
                        if (i + 1 >= argc) fail(@"--list requires a name", 1);
                        listName = utf8Arg(argv[++i], @"--list");
                        continue;
                    }
                    if (!stopFlags && isFlagToken(argv[i])) fail([NSString stringWithFormat:@"Unknown flag: %s", argv[i]], 1);
                    if (!rawJson) rawJson = utf8Arg(argv[i], @"json");
                    else fail([NSString stringWithFormat:@"Unexpected argument: %s", argv[i]], 1);
                }
                if (!rawJson) rawJson = readImplicitStdinOrFail(@"Usage: mac-apps-ctl reminders create-many [<json-array|->] [--list <name>] [--create-list] [--compact]");
                else if ([rawJson isEqualToString:@"-"]) rawJson = readStdinUtf8();
                NSError *jErr = nil;
                id parsed = [NSJSONSerialization JSONObjectWithData:[rawJson dataUsingEncoding:NSUTF8StringEncoding] options:0 error:&jErr];
                if (![parsed isKindOfClass:[NSArray class]]) fail(@"create-many expects a JSON array of titles or {title, notes} objects", 1);
                NSArray *arr = (NSArray *)parsed;
                if (arr.count == 0 || arr.count > 100) fail(@"create-many requires 1..100 items", 1);
                NSMutableArray<NSDictionary *> *items = [NSMutableArray array];
                for (id el in arr) {
                    if ([el isKindOfClass:[NSString class]] && [(NSString *)el length] > 0) {
                        [items addObject:@{@"title": el}];
                    } else if ([el isKindOfClass:[NSDictionary class]] && [el[@"title"] isKindOfClass:[NSString class]] && [(NSString *)el[@"title"] length] > 0) {
                        NSMutableDictionary *d = [@{@"title": el[@"title"]} mutableCopy];
                        if ([el[@"notes"] isKindOfClass:[NSString class]]) d[@"notes"] = el[@"notes"];
                        [items addObject:d];
                    } else {
                        fail(@"Each create-many entry must be a non-empty string or {\"title\":\"...\"}", 1);
                    }
                }
                NSMutableDictionary *p = [@{@"items": items, @"createList": @(createList)} mutableCopy];
                if (listName.length > 0) p[@"list"] = listName;
                NSDictionary *res = runJxaJson(kJxaRemindersCreate, p);
                if (compact) printf("ok created=%lu list=%s\n", (unsigned long)items.count, [(NSString *)res[@"list"] UTF8String]);
                else puts(jsonStr(res, YES).UTF8String);
                return 0;
            }
            fail([NSString stringWithFormat:@"Unsupported reminders subcommand '%@' (supported: lists, list, create, create-many)", sub], 1);
        }

        // ---------------------------------------------------------- CALENDAR
        if ([domain isEqualToString:@"calendar"]) {
            if ([sub isEqualToString:@"lists"]) {
                BOOL compact = NO;
                for (int i = 3; i < argc; i++) {
                    if (strcmp(argv[i], "--compact") == 0) compact = YES;
                    else fail([NSString stringWithFormat:@"Unknown argument: %s", argv[i]], 1);
                }
                NSDictionary *res = runJxaJson(kJxaCalendarLists, @{});
                if (compact) {
                    for (NSString *c in (NSArray *)res[@"calendars"]) puts(c.UTF8String);
                } else puts(jsonStr(res, YES).UTF8String);
                return 0;
            }
            if ([sub isEqualToString:@"events"]) {
                NSString *calName = nil;
                long long days = 7;
                BOOL compact = NO, stopFlags = NO;
                for (int i = 3; i < argc; i++) {
                    if (!stopFlags && strcmp(argv[i], "--") == 0) { stopFlags = YES; continue; }
                    if (!stopFlags && strcmp(argv[i], "--compact") == 0) { compact = YES; continue; }
                    if (!stopFlags && strcmp(argv[i], "--calendar") == 0) {
                        if (i + 1 >= argc) fail(@"--calendar requires a name", 1);
                        calName = utf8Arg(argv[++i], @"--calendar");
                        continue;
                    }
                    if (!stopFlags && strcmp(argv[i], "--days") == 0) {
                        if (i + 1 >= argc) fail(@"--days requires an integer", 1);
                        char *ep = NULL;
                        long long v = strtoll(argv[++i], &ep, 10);
                        if (!ep || *ep != '\0' || v < 1 || v > 90) fail(@"--days must be 1..90", 1);
                        days = v;
                        continue;
                    }
                    fail([NSString stringWithFormat:@"Unknown argument: %s", argv[i]], 1);
                }
                NSDate *now = [NSDate date];
                double fromMs = floor([now timeIntervalSince1970] * 1000.0);
                double toMs = fromMs + (double)days * 86400000.0;
                BOOL notFound = NO;
                NSDictionary *res = tryCalendarEventsEventKit(calName, fromMs, toMs, &notFound);
                if (!res && notFound) {
                    fail([NSString stringWithFormat:@"Calendar not found: %@", calName], 3);
                }
                if (!res) {
                    res = tryCalendarEventsSqlite(calName, fromMs, toMs, &notFound);
                    if (!res && notFound) {
                        fail([NSString stringWithFormat:@"Calendar not found: %@", calName], 3);
                    }
                }
                if (!res) {
                    NSMutableDictionary *p = [@{@"fromMs": @(fromMs), @"toMs": @(toMs)} mutableCopy];
                    if (calName.length > 0) p[@"calendar"] = calName;
                    res = runJxaJson(kJxaCalendarEvents, p);
                }
                if (compact) {
                    NSArray *evs = res[@"events"];
                    for (NSDictionary *e in evs) {
                        printf("%s | %s | %s\n", [(NSString *)e[@"start"] UTF8String], [(NSString *)e[@"calendar"] UTF8String], [(NSString *)e[@"title"] UTF8String]);
                    }
                    if (evs.count == 0) puts("(none)");
                } else puts(jsonStr(res, YES).UTF8String);
                return 0;
            }
            if ([sub isEqualToString:@"create"]) {
                NSString *title = nil, *calName = nil, *startStr = nil, *endStr = nil, *notes = nil;
                long long durationMin = -1;
                BOOL createCal = NO, compact = NO, stopFlags = NO;
                for (int i = 3; i < argc; i++) {
                    if (!stopFlags && strcmp(argv[i], "--") == 0) { stopFlags = YES; continue; }
                    if (!stopFlags && strcmp(argv[i], "--compact") == 0) { compact = YES; continue; }
                    if (!stopFlags && strcmp(argv[i], "--create-calendar") == 0) { createCal = YES; continue; }
                    if (!stopFlags && strcmp(argv[i], "--calendar") == 0) {
                        if (i + 1 >= argc) fail(@"--calendar requires a name", 1);
                        calName = utf8Arg(argv[++i], @"--calendar");
                        continue;
                    }
                    if (!stopFlags && strcmp(argv[i], "--start") == 0) {
                        if (i + 1 >= argc) fail(@"--start requires a date/time", 1);
                        startStr = utf8Arg(argv[++i], @"--start");
                        continue;
                    }
                    if (!stopFlags && strcmp(argv[i], "--end") == 0) {
                        if (i + 1 >= argc) fail(@"--end requires a date/time", 1);
                        endStr = utf8Arg(argv[++i], @"--end");
                        continue;
                    }
                    if (!stopFlags && strcmp(argv[i], "--duration") == 0) {
                        if (i + 1 >= argc) fail(@"--duration requires minutes", 1);
                        char *ep = NULL;
                        long long v = strtoll(argv[++i], &ep, 10);
                        if (!ep || *ep != '\0' || v < 1 || v > 1440) fail(@"--duration must be 1..1440 minutes", 1);
                        durationMin = v;
                        continue;
                    }
                    if (!stopFlags && strcmp(argv[i], "--notes") == 0) {
                        if (i + 1 >= argc) fail(@"--notes requires text", 1);
                        notes = utf8Arg(argv[++i], @"--notes");
                        continue;
                    }
                    if (!stopFlags && isFlagToken(argv[i])) fail([NSString stringWithFormat:@"Unknown flag: %s", argv[i]], 1);
                    if (!title) title = utf8Arg(argv[i], @"title");
                    else fail([NSString stringWithFormat:@"Unexpected argument: %s", argv[i]], 1);
                }
                if (!title || title.length == 0 || !calName || calName.length == 0 || !startStr) {
                    fail(@"Usage: mac-apps-ctl calendar create <title> --calendar <name> --start <ISO|tomorrow 15:00> [--end <ISO|tomorrow 15:30> | --duration <min>]", 1);
                }
                NSDate *sd = parseLocalDateSpec(startStr);
                if (!sd) fail([NSString stringWithFormat:@"Invalid --start date/time: %@", startStr], 1);
                NSDate *ed = nil;
                if (endStr) {
                    ed = parseLocalDateSpec(endStr);
                    if (!ed) fail([NSString stringWithFormat:@"Invalid --end date/time: %@", endStr], 1);
                } else {
                    long long mins = (durationMin > 0) ? durationMin : 30;
                    ed = [sd dateByAddingTimeInterval:(double)mins * 60.0];
                }
                if ([ed timeIntervalSinceDate:sd] <= 0) fail(@"--end must be after --start", 1);
                NSMutableDictionary *p = [@{
                    @"title": title,
                    @"calendar": calName,
                    @"startMs": @(floor([sd timeIntervalSince1970] * 1000.0)),
                    @"endMs": @(floor([ed timeIntervalSince1970] * 1000.0)),
                    @"createCalendar": @(createCal)
                } mutableCopy];
                if (notes.length > 0) p[@"notes"] = notes;
                NSDictionary *res = runJxaJson(kJxaCalendarCreate, p);
                if (compact) printf("ok event created: %s on %s\n", title.UTF8String, calName.UTF8String);
                else puts(jsonStr(res, YES).UTF8String);
                return 0;
            }
            fail([NSString stringWithFormat:@"Unsupported calendar subcommand '%@' (supported: lists, events, create)", sub], 1);
        }

        // ---------------------------------------------------------- MAIL (DRAFT ONLY - NEVER SEND)
        if ([domain isEqualToString:@"mail"]) {
            if ([sub isEqualToString:@"draft"]) {
                NSMutableArray<NSString *> *toList = [NSMutableArray array];
                NSMutableArray<NSString *> *ccList = [NSMutableArray array];
                NSString *subject = nil, *body = nil;
                BOOL compact = NO, stopFlags = NO;
                for (int i = 3; i < argc; i++) {
                    if (!stopFlags && strcmp(argv[i], "--") == 0) { stopFlags = YES; continue; }
                    if (!stopFlags && strcmp(argv[i], "--compact") == 0) { compact = YES; continue; }
                    if (!stopFlags && strcmp(argv[i], "--to") == 0) {
                        if (i + 1 >= argc) fail(@"--to requires an email address", 1);
                        NSString *addr = utf8Arg(argv[++i], @"--to");
                        if (addr.length == 0 || ![addr containsString:@"@"]) fail(@"Invalid --to email address", 1);
                        [toList addObject:addr];
                        continue;
                    }
                    if (!stopFlags && strcmp(argv[i], "--cc") == 0) {
                        if (i + 1 >= argc) fail(@"--cc requires an email address", 1);
                        NSString *addr = utf8Arg(argv[++i], @"--cc");
                        if (addr.length == 0 || ![addr containsString:@"@"]) fail(@"Invalid --cc email address", 1);
                        [ccList addObject:addr];
                        continue;
                    }
                    if (!stopFlags && strcmp(argv[i], "--subject") == 0) {
                        if (i + 1 >= argc) fail(@"--subject requires text", 1);
                        subject = utf8Arg(argv[++i], @"--subject");
                        continue;
                    }
                    if (!stopFlags && strcmp(argv[i], "--body") == 0) {
                        if (i + 1 >= argc) fail(@"--body requires text or '-'", 1);
                        body = utf8Arg(argv[++i], @"--body");
                        continue;
                    }
                    fail([NSString stringWithFormat:@"Unknown argument for mail draft: %s", argv[i]], 1);
                }
                if (toList.count == 0 || !subject) {
                    fail(@"Usage: mac-apps-ctl mail draft --to <addr> --subject <subj> [--body <text|->] [--cc <addr>] [--compact]", 1);
                }
                if (!body) body = readImplicitStdinOrFail(@"Usage: mac-apps-ctl mail draft --to <addr> --subject <subj> [--body <text|->] [--cc <addr>] [--compact]");
                else if ([body isEqualToString:@"-"]) body = readStdinUtf8();
                NSDictionary *res = runJxaJson(kJxaMailDraft, @{
                    @"to": toList,
                    @"cc": ccList,
                    @"subject": subject,
                    @"body": body
                });
                if (compact) printf("ok draft saved (not sent): %s\n", subject.UTF8String);
                else puts(jsonStr(res, YES).UTF8String);
                return 0;
            }
            fail([NSString stringWithFormat:@"Unsupported mail subcommand '%@' (only 'draft' is supported; sending mail is intentionally blocked)", sub], 1);
        }

        fail([NSString stringWithFormat:@"Unknown command '%@' (supported: notes, reminders, calendar, mail)", domain], 1);
    }
}
