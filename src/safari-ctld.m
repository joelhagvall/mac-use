// safari-ctld.m - Native Objective-C/C raw-AppleEvent daemon & oneshot engine for safari-ctl.
// Zero osascript, zero JXA, zero ScriptingBridge: sends binary AESendMessage directly to Safari's PID,
// caches tab targets (speculative 1-AE execution with matchType/URL verification) and in-page
// window.__sctl v7 runtime, and schedules wait/fetch/select/wait-download cooperatively off gAEQueue.

#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <CommonCrypto/CommonDigest.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreServices/CoreServices.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#include <fnmatch.h>
#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <mach-o/dyld.h>
#include <mach/mach_time.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <stdatomic.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

static const double IDLE_TIMEOUT_SEC = 600.0;
static const DescType AE_MISSING_VALUE = 'msng'; // cMissingValue, declared only in the OpenScripting headers
// An unanswered extension permission prompt makes Safari hold page scripts in every tab, not only the prompting one.
static NSString *const AE_TIMEOUT_MSG = @"Safari AppleEvent timed out (AE -1712). If Safari shows an extension permission prompt, "
    @"page scripts are blocked in every tab until the user answers it; ask the user instead of retrying.";
static const uint32_t MAX_FRAME_BYTES = 32u * 1024u * 1024u;
static const uint32_t REPLY_OK = 0;
static const uint32_t REPLY_STALE = 1;

#import <mach/mach.h>
#import <dirent.h>

static long daemonRssKb(void) {
    struct mach_task_basic_info info;
    mach_msg_type_number_t count = MACH_TASK_BASIC_INFO_COUNT;
    if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO, (task_info_t)&info, &count) != KERN_SUCCESS) return 0;
    return (long)(info.resident_size / 1024);
}

static long daemonOpenFdCount(void) {
    DIR *d = opendir("/dev/fd");
    if (!d) return -1;
    long n = 0;
    struct dirent *ent;
    while ((ent = readdir(d)) != NULL) {
        if (ent->d_name[0] == '.' && (ent->d_name[1] == '\0' || (ent->d_name[1] == '.' && ent->d_name[2] == '\0'))) continue;
        n++;
    }
    closedir(d);
    return n > 0 ? (n - 1) : 0;
}

// Global daemon state (gLastActivity, gInFlight, gShouldExit, gTabCache, gKnownTabs, gRuntimeLoadedTabs, gActiveTab* protected by gStateLock)
static dispatch_queue_t gAEQueue;
static NSLock *gStateLock;
static NSMutableDictionary<NSString *, NSDictionary *> *gTabCache; // needle -> {win, tab, matchType, url}
static void putTabCacheEntry(NSString *needle, NSDictionary *entry) {
    if (!needle || !entry) return;
    if (gTabCache.count >= 256 && !gTabCache[needle]) [gTabCache removeAllObjects];
    gTabCache[needle] = entry;
}
static NSArray<NSDictionary *> *gKnownTabs = nil; // [{win, tab, url, title}] speculative lookup hint (always verified in WebKit)
static NSMutableSet<NSString *> *gRuntimeLoadedTabs = nil; // @"W:T|URL" tabs where gRuntimeBuild is already injected
static int gActiveTabIdx = -1;
static NSString *gActiveTabUrl = nil;
static double gActiveTabAt = 0;
static _Atomic pid_t gSafariPid = 0; // looked up on gAEQueue; pipelined replies may clear it off-queue
static NSString *gRuntimeJS = nil;
static NSString *gRuntimeBuild = @"v7-empty";
static NSString *gRuntimePath = nil;
static NSString *gVersionStamp = nil;
static NSString *gSocketPath = nil;
static double gStartedAt = 0;
static double gLastActivity = 0;
static long gInFlight = 0;
static long gActiveOsTx = 0;
static BOOL gShouldExit = NO;
static int gStopPipe[2] = {-1, -1};
static _Atomic long gRequests = 0;
static _Atomic long gTabCacheHits = 0;
static _Atomic long gTabCacheMisses = 0;
static _Atomic long gRuntimeHits = 0;
static _Atomic long gRuntimeInits = 0;

static double nowMono(void) {
    static mach_timebase_info_data_t tb = {0, 0};
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        mach_timebase_info(&tb);
    });
    return (double)mach_absolute_time() * (double)tb.numer / (double)tb.denom / 1e9;
}

static void signalDaemonStop(void) {
    int wfd = -1;
    [gStateLock lock];
    gShouldExit = YES;
    wfd = gStopPipe[1];
    [gStateLock unlock];
    if (wfd >= 0) {
        uint8_t b = 1;
        (void)write(wfd, &b, 1);
    }
}

static BOOL isStrictJsonBool(id v) {
    return [v isKindOfClass:[NSNumber class]] && CFGetTypeID((__bridge CFTypeRef)v) == CFBooleanGetTypeID();
}

static BOOL isStrictJsonTrue(id v) {
    return isStrictJsonBool(v) && [(NSNumber *)v boolValue];
}

static BOOL isStrictJsonNumber(id v) {
    if (![v isKindOfClass:[NSNumber class]] || isStrictJsonBool(v)) return NO;
    double d = [(NSNumber *)v doubleValue];
    return isfinite(d);
}

static NSString *uniqueSentinel(NSString *tag) {
    uint8_t rnd[12];
    arc4random_buf(rnd, sizeof(rnd));
    NSMutableString *hex = [NSMutableString stringWithCapacity:24];
    for (size_t i = 0; i < sizeof(rnd); i++) [hex appendFormat:@"%02x", rnd[i]];
    return [NSString stringWithFormat:@"__SCTL_%@_%@__", tag, hex];
}

static NSString *computeRuntimeBuildHash(NSString *js) {
    NSData *d = [js dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(d.bytes, (CC_LONG)d.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:16];
    for (int i = 0; i < 8; i++) [hex appendFormat:@"%02x", digest[i]];
    return [NSString stringWithFormat:@"v7-%@", hex];
}

static NSString *executablePath(void) {
    uint32_t sz = 0;
    _NSGetExecutablePath(NULL, &sz);
    char *buf = calloc(sz + 1, 1);
    NSString *res = @"";
    if (_NSGetExecutablePath(buf, &sz) == 0) {
        char *real = realpath(buf, NULL);
        if (real) {
            res = [NSString stringWithUTF8String:real];
            free(real);
        } else {
            res = [NSString stringWithUTF8String:buf];
        }
    }
    free(buf);
    return res;
}

#ifndef MAC_USE_VERSION
#define MAC_USE_VERSION "dev"
#endif
#ifndef DEFAULT_SHARE_DIR
#define DEFAULT_SHARE_DIR ""
#endif

static NSString *resolveRuntimeJSPath(void) {
    const char *env = getenv("SAFARI_CTL_RUNTIME");
    if (env && *env) return [NSString stringWithUTF8String:env];
    NSString *dir = [executablePath() stringByDeletingLastPathComponent];
    NSString *sib = [dir stringByAppendingPathComponent:@"safari-runtime.js"];
    if ([[NSFileManager defaultManager] isReadableFileAtPath:sib]) return sib;
    if (DEFAULT_SHARE_DIR[0] != '\0') {
        NSString *def = [[NSString stringWithUTF8String:DEFAULT_SHARE_DIR] stringByAppendingPathComponent:@"safari-runtime.js"];
        if ([[NSFileManager defaultManager] isReadableFileAtPath:def]) return def;
    }
    return [NSHomeDirectory() stringByAppendingPathComponent:@".local/share/mac-use/safari-runtime.js"];
}

static NSString *computeVersionStamp(void) {
    NSString *exe = executablePath();
    struct stat st1;
    long long m1 = 0, s1 = 0;
    if (stat(exe.UTF8String, &st1) == 0) {
        m1 = (long long)st1.st_mtimespec.tv_sec;
        s1 = (long long)st1.st_size;
    }
    NSString *rtHash = @"0000000000000000";
    if (gRuntimePath.length > 0) {
        NSData *rd = [NSData dataWithContentsOfFile:gRuntimePath];
        if (rd) {
            unsigned char digest[CC_SHA256_DIGEST_LENGTH];
            CC_SHA256(rd.bytes, (CC_LONG)rd.length, digest);
            NSMutableString *hex = [NSMutableString stringWithCapacity:16];
            for (int i = 0; i < 8; i++) [hex appendFormat:@"%02x", digest[i]];
            rtHash = hex;
        }
    }
    return [NSString stringWithFormat:@"v3-%lld:%lld-h%@-%@", m1, s1, rtHash, exe];
}

// MARK: - JSON Helpers

static NSString *jsonEncode(id obj, BOOL pretty) {
    if (!obj) return @"null";
    NSJSONWritingOptions opts = NSJSONWritingWithoutEscapingSlashes | NSJSONWritingSortedKeys;
    if (pretty) opts |= NSJSONWritingPrettyPrinted;
    NSData *d = [NSJSONSerialization dataWithJSONObject:obj options:opts error:nil];
    if (!d) return @"null";
    return [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] ?: @"null";
}

static NSString *jsonStringLiteral(NSString *s) {
    NSData *d = [NSJSONSerialization dataWithJSONObject:@[s ?: @""] options:NSJSONWritingWithoutEscapingSlashes error:nil];
    if (!d || d.length < 2) return @"\"\"";
    NSString *arr = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
    return [arr substringWithRange:NSMakeRange(1, arr.length - 2)];
}

// Shared between standalone `navigate` and `batch navigate` (C12/N5): classify same origin+pathname+search
// with any non-empty target hash (including identical #hash) as 'same' so no reload wait hangs.
static NSString *buildNavTokenClassifyJS(NSString *navTok, NSString *url) {
    return [NSString stringWithFormat:
        @"(()=>{window.__sctlNavTok=%@;try{const a=new URL(location.href),b=new URL(%@,location.href);"
        @"return (a.origin===b.origin&&a.pathname===b.pathname&&a.search===b.search&&b.hash!=='')?'same':'new';}catch(e){return 'new';}})()",
        jsonStringLiteral(navTok), jsonStringLiteral(url)];
}

static id jsonParse(NSString *s) {
    if (!s || s.length == 0) return nil;
    NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding];
    return [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
}

// MARK: - Response Container

@interface CmdResult : NSObject
@property (nonatomic) int32_t exitCode;
@property (nonatomic, copy) NSString *stdoutStr;
@property (nonatomic, copy) NSString *stderrStr;
+ (instancetype)ok:(NSString *)out;
+ (instancetype)fail:(NSString *)errMsg code:(int32_t)code;
+ (instancetype)rawErr:(NSString *)rawStderr code:(int32_t)code;
@end

@implementation CmdResult
+ (instancetype)ok:(NSString *)out {
    CmdResult *r = [CmdResult new];
    r.exitCode = 0;
    r.stdoutStr = out ? ([out hasSuffix:@"\n"] ? out : [out stringByAppendingString:@"\n"]) : @"\n";
    r.stderrStr = @"";
    return r;
}
+ (instancetype)fail:(NSString *)errMsg code:(int32_t)code {
    CmdResult *r = [CmdResult new];
    r.exitCode = code;
    r.stdoutStr = @"";
    r.stderrStr = [jsonEncode(@{@"ok": @NO, @"error": errMsg ?: @"error"}, NO) stringByAppendingString:@"\n"];
    return r;
}
+ (instancetype)rawErr:(NSString *)rawStderr code:(int32_t)code {
    CmdResult *r = [CmdResult new];
    r.exitCode = code;
    r.stdoutStr = @"";
    r.stderrStr = rawStderr ? ([rawStderr hasSuffix:@"\n"] ? rawStderr : [rawStderr stringByAppendingString:@"\n"]) : @"";
    return r;
}
@end

// MARK: - Raw AppleEvent Safari Engine (always executed on gAEQueue)

static pid_t lookupSafariPidLocked(void) {
    pid_t cached = gSafariPid;
    if (cached > 0 && kill(cached, 0) == 0) {
        char pname[PROC_PIDPATHINFO_MAXSIZE];
        if (proc_name(cached, pname, sizeof(pname)) > 0 && strcmp(pname, "Safari") == 0) {
            return cached;
        }
    }
    gSafariPid = 0;
    int bufSize = proc_listallpids(NULL, 0);
    if (bufSize <= 0) return 0;
    int cap = bufSize + 128;
    pid_t *pids = calloc((size_t)cap, sizeof(pid_t));
    if (!pids) return 0;
    int count = proc_listallpids(pids, cap * (int)sizeof(pid_t));
    if (count > cap) count = cap;
    pid_t found = 0;
    for (int i = 0; i < count; i++) {
        if (pids[i] <= 0) continue;
        char pname[64];
        if (proc_name(pids[i], pname, sizeof(pname)) > 0 && strcmp(pname, "Safari") == 0) {
            char pathbuf[PROC_PIDPATHINFO_MAXSIZE];
            if (proc_pidpath(pids[i], pathbuf, sizeof(pathbuf)) > 0 &&
                strstr(pathbuf, "/Safari.app/Contents/MacOS/Safari") != NULL) {
                found = pids[i];
                break;
            }
        }
    }
    free(pids);
    gSafariPid = found;
    return found;
}

static OSStatus makeTabSpecifier(int winIdx, int tabIdx, AEDesc *outSpec) {
    AEInitializeDesc(outSpec);
    AEDesc nullDesc, winIdxDesc, winSpec, tabKeyDesc;
    AEInitializeDesc(&nullDesc);
    AEInitializeDesc(&winIdxDesc);
    AEInitializeDesc(&winSpec);
    AEInitializeDesc(&tabKeyDesc);

    OSStatus err = AECreateDesc(typeNull, NULL, 0, &nullDesc);
    SInt32 w = winIdx;
    if (err == noErr) err = AECreateDesc(typeSInt32, &w, sizeof(w), &winIdxDesc);
    if (err == noErr) err = CreateObjSpecifier(cWindow, &nullDesc, formAbsolutePosition, &winIdxDesc, false, &winSpec);
    AEDisposeDesc(&nullDesc);
    AEDisposeDesc(&winIdxDesc);
    if (err != noErr) {
        AEDisposeDesc(&winSpec);
        return err;
    }

    if (tabIdx <= 0) {
        DescType prop = 'cTab';
        err = AECreateDesc(typeType, &prop, sizeof(prop), &tabKeyDesc);
        if (err == noErr) err = CreateObjSpecifier(typeProperty, &winSpec, formPropertyID, &tabKeyDesc, false, outSpec);
    } else {
        SInt32 t = tabIdx;
        err = AECreateDesc(typeSInt32, &t, sizeof(t), &tabKeyDesc);
        if (err == noErr) err = CreateObjSpecifier('bTab', &winSpec, formAbsolutePosition, &tabKeyDesc, false, outSpec);
    }
    AEDisposeDesc(&winSpec);
    AEDisposeDesc(&tabKeyDesc);
    return err;
}

static NSString *aeDescToString(const AEDesc *desc) {
    if (!desc) return @"";
    // AppleScript's "missing value" (URL of a blank tab) would otherwise coerce to the literal text "msng"
    DescType typeCode = 0;
    if (desc->descriptorType == typeType &&
        AEGetDescData(desc, &typeCode, sizeof(typeCode)) == noErr && typeCode == AE_MISSING_VALUE) return @"";
    AEDesc coerced;
    AEInitializeDesc(&coerced);
    if (AECoerceDesc(desc, typeUTF8Text, &coerced) == noErr) {
        Size sz = AEGetDescDataSize(&coerced);
        if (sz < 0 || (uint64_t)sz > MAX_FRAME_BYTES) {
            AEDisposeDesc(&coerced);
            return @"";
        }
        char *buf = malloc((size_t)sz + 1);
        if (!buf) {
            AEDisposeDesc(&coerced);
            return @"";
        }
        if (AEGetDescData(&coerced, buf, sz) != noErr) {
            free(buf);
            AEDisposeDesc(&coerced);
            return @"";
        }
        buf[sz] = '\0';
        NSString *s = [[NSString alloc] initWithBytesNoCopy:buf length:(NSUInteger)sz encoding:NSUTF8StringEncoding freeWhenDone:YES];
        AEDisposeDesc(&coerced);
        if (!s) {
            free(buf);
            return @"";
        }
        return s;
    }
    AEDisposeDesc(&coerced);
    return @"";
}

static NSString *aeExtractReplyErrorEx(const AppleEvent *reply, OSStatus sendErr, OSStatus *outErrNum) {
    if (outErrNum) *outErrNum = noErr;
    if (sendErr != noErr) {
        if (outErrNum) *outErrNum = sendErr;
        if (sendErr == procNotFound) {
            gSafariPid = 0;
            return @"Safari is not running.";
        }
        if (sendErr == errAETimeout) return AE_TIMEOUT_MSG;
        return [NSString stringWithFormat:@"AppleEvent send error (%d)", (int)sendErr];
    }
    SInt32 errNum = 0;
    if (AEGetParamPtr(reply, keyErrorNumber, typeSInt32, NULL, &errNum, sizeof(errNum), NULL) == noErr && errNum != 0) {
        if (outErrNum) *outErrNum = (OSStatus)errNum;
        AEDesc errDesc;
        NSString *errStr = @"";
        if (AEGetParamDesc(reply, keyErrorString, typeUTF8Text, &errDesc) == noErr) {
            errStr = aeDescToString(&errDesc);
            AEDisposeDesc(&errDesc);
        }
        if (errStr.length > 0) return errStr;
        if (errNum == errAENoSuchObject) {
            return @"Safari tab or window not found (AE -1728); run 'safari-ctl tabs' to check open tabs.";
        }
        if (errNum == errAEIllegalIndex) {
            return @"Safari tab or window index out of range (AE -1719); run 'safari-ctl tabs' to check open tabs.";
        }
        if (errNum == -1743 /* errAEEventNotPermitted */) {
            return @"Automation permission denied for Safari (AE -1743); check System Settings -> Privacy & Security -> Automation.";
        }
        if (errNum == errAEEventNotHandled) {
            return @"Safari rejected AppleEvent (AE -1708); enable Safari -> Settings -> Developer -> Allow JavaScript from Apple Events.";
        }
        if (errNum == errAETimeout) {
            return AE_TIMEOUT_MSG;
        }
        return [NSString stringWithFormat:@"Safari AppleEvent error (%d)", (int)errNum];
    }
    return nil;
}

static NSString *aeExtractReplyError(const AppleEvent *reply, OSStatus sendErr) {
    return aeExtractReplyErrorEx(reply, sendErr, NULL);
}

static BOOL isMissingTabAEError(OSStatus err) {
    return err == errAENoSuchObject || err == errAEIllegalIndex;
}

static long aeTicksForSeconds(double timeoutSec, double defaultSec, double maxSec) {
    double s = (timeoutSec > 0) ? MIN(timeoutSec, maxSec) : defaultSec;
    long ticks = (long)llround(s * 60.0);
    return ticks < 1L ? 1L : ticks;
}

// On failure *evt is already disposed.
static OSStatus buildTabJSEvent(pid_t pid, int winIdx, int tabIdx, NSString *js, AppleEvent *evt) {
    AEAddressDesc addr;
    AEDesc tabSpec;
    AEInitializeDesc(&addr);
    AEInitializeDesc(evt);
    AEInitializeDesc(&tabSpec);
    OSStatus err = AECreateDesc(typeKernelProcessID, &pid, sizeof(pid), &addr);
    if (err == noErr) err = AECreateAppleEvent('sfri', 'dojs', &addr, kAutoGenerateReturnID, kAnyTransactionID, evt);
    AEDisposeDesc(&addr);
    NSData *jsData = [js dataUsingEncoding:NSUTF8StringEncoding];
    if (err == noErr) err = AEPutParamPtr(evt, keyDirectObject, typeUTF8Text, jsData.bytes, (Size)jsData.length);
    if (err == noErr) err = makeTabSpecifier(winIdx, tabIdx, &tabSpec);
    if (err == noErr) err = AEPutParamDesc(evt, 'dcnm', &tabSpec);
    AEDisposeDesc(&tabSpec);
    if (err != noErr) AEDisposeDesc(evt);
    return err;
}

static NSString *parseTextReply(const AppleEvent *reply) {
    AEDesc res;
    if (AEGetParamDesc(reply, keyDirectObject, typeWildCard, &res) != noErr) return @"";
    NSString *out = aeDescToString(&res);
    AEDisposeDesc(&res);
    return out;
}

static NSString *aeDoJSLocked(int winIdx, int tabIdx, NSString *js, double timeoutSec, NSString **errOut, OSStatus *osErrOut) {
    pid_t pid = lookupSafariPidLocked();
    if (pid <= 0) {
        if (errOut) *errOut = @"Safari is not running.";
        if (osErrOut) *osErrOut = procNotFound;
        return nil;
    }
    AppleEvent evt, reply;
    AEInitializeDesc(&reply);
    OSStatus bErr = buildTabJSEvent(pid, winIdx, tabIdx, js, &evt);
    if (bErr != noErr) {
        if (errOut) *errOut = [NSString stringWithFormat:@"Failed to build Safari AppleEvent (%d).", (int)bErr];
        if (osErrOut) *osErrOut = bErr;
        return nil;
    }

    long ticks = timeoutSec > 0 ? aeTicksForSeconds(timeoutSec, 15.0, 300.0) : kAEDefaultTimeout;
    OSStatus err = AESendMessage(&evt, &reply, kAEWaitReply | kAENeverInteract, ticks);
    AEDisposeDesc(&evt);

    OSStatus replyCode = noErr;
    NSString *replyErr = aeExtractReplyErrorEx(&reply, err, &replyCode);
    if (replyErr) {
        if (errOut) *errOut = replyErr;
        if (osErrOut) *osErrOut = (replyCode != noErr) ? replyCode : err;
        AEDisposeDesc(&reply);
        return nil;
    }

    NSString *out = parseTextReply(&reply);
    AEDisposeDesc(&reply);
    if (osErrOut) *osErrOut = noErr;
    return out;
}

static void buildAllTabsPropEvent(pid_t pid, DescType propCode, AppleEvent *evt) {
    AEAddressDesc addr;
    AECreateDesc(typeKernelProcessID, &pid, sizeof(pid), &addr);
    AECreateAppleEvent(kAECoreSuite, kAEGetData, &addr, kAutoGenerateReturnID, kAnyTransactionID, evt);
    AEDisposeDesc(&addr);

    AEDesc nullDesc, allDesc, allWins, allTabs, propDesc, propSpec;
    AECreateDesc(typeNull, NULL, 0, &nullDesc);
    DescType allOrd = kAEAll;
    AECreateDesc(typeAbsoluteOrdinal, &allOrd, sizeof(allOrd), &allDesc);
    CreateObjSpecifier(cWindow, &nullDesc, formAbsolutePosition, &allDesc, false, &allWins);
    CreateObjSpecifier('bTab', &allWins, formAbsolutePosition, &allDesc, false, &allTabs);
    AECreateDesc(typeType, &propCode, sizeof(propCode), &propDesc);
    CreateObjSpecifier(typeProperty, &allTabs, formPropertyID, &propDesc, false, &propSpec);
    AEPutParamDesc(evt, keyDirectObject, &propSpec);
    AEDisposeDesc(&nullDesc); AEDisposeDesc(&allDesc); AEDisposeDesc(&allWins);
    AEDisposeDesc(&allTabs); AEDisposeDesc(&propDesc); AEDisposeDesc(&propSpec);
}

static NSArray<NSArray<NSString *> *> *parseAllTabsPropReply(const AppleEvent *reply) {
    NSMutableArray *wins = [NSMutableArray array];
    AEDesc res;
    if (AEGetParamDesc(reply, keyDirectObject, typeAEList, &res) == noErr) {
        long wCount = 0;
        AECountItems(&res, &wCount);
        for (long w = 1; w <= wCount; w++) {
            AEDesc wList;
            if (AEGetNthDesc(&res, w, typeAEList, NULL, &wList) == noErr) {
                NSMutableArray *tabs = [NSMutableArray array];
                long tCount = 0;
                AECountItems(&wList, &tCount);
                for (long t = 1; t <= tCount; t++) {
                    AEDesc item;
                    if (AEGetNthDesc(&wList, t, typeWildCard, NULL, &item) == noErr) {
                        [tabs addObject:aeDescToString(&item)];
                        AEDisposeDesc(&item);
                    } else {
                        [tabs addObject:@""];
                    }
                }
                [wins addObject:tabs];
                AEDisposeDesc(&wList);
            } else {
                [wins addObject:@[]];
            }
        }
        AEDisposeDesc(&res);
    }
    return wins;
}

static NSArray<NSArray<NSString *> *> *aeGetAllTabPropLockedWithTimeout(DescType propCode, double timeoutSec, NSString **errOut) {
    pid_t pid = lookupSafariPidLocked();
    if (pid <= 0) {
        if (errOut) *errOut = @"Safari is not running.";
        return nil;
    }
    AppleEvent evt, reply;
    AEInitializeDesc(&reply);
    buildAllTabsPropEvent(pid, propCode, &evt);
    long ticks = aeTicksForSeconds(timeoutSec, 10.0, 10.0);
    OSStatus err = AESendMessage(&evt, &reply, kAEWaitReply | kAENeverInteract, ticks);
    AEDisposeDesc(&evt);

    NSString *replyErr = aeExtractReplyError(&reply, err);
    if (replyErr) {
        if (errOut) *errOut = replyErr;
        AEDisposeDesc(&reply);
        return nil;
    }

    NSArray *wins = parseAllTabsPropReply(&reply);
    AEDisposeDesc(&reply);
    return wins;
}

static NSArray<NSArray<NSString *> *> *aeGetAllTabPropLocked(DescType propCode, NSString **errOut) {
    return aeGetAllTabPropLockedWithTimeout(propCode, 10.0, errOut);
}

static void buildCurrentTabIndexEventForWindow(pid_t pid, int winIdx, AppleEvent *evt) {
    AEAddressDesc addr;
    AECreateDesc(typeKernelProcessID, &pid, sizeof(pid), &addr);
    AECreateAppleEvent(kAECoreSuite, kAEGetData, &addr, kAutoGenerateReturnID, kAnyTransactionID, evt);
    AEDisposeDesc(&addr);

    AEDesc nullDesc, wDesc, winSpec, ctDesc, ctSpec, idxDesc, idxSpec;
    AECreateDesc(typeNull, NULL, 0, &nullDesc);
    SInt32 w = winIdx > 0 ? winIdx : 1;
    AECreateDesc(typeSInt32, &w, sizeof(w), &wDesc);
    CreateObjSpecifier(cWindow, &nullDesc, formAbsolutePosition, &wDesc, false, &winSpec);
    DescType ct = 'cTab';
    AECreateDesc(typeType, &ct, sizeof(ct), &ctDesc);
    CreateObjSpecifier(typeProperty, &winSpec, formPropertyID, &ctDesc, false, &ctSpec);
    DescType px = 'pidx';
    AECreateDesc(typeType, &px, sizeof(px), &idxDesc);
    CreateObjSpecifier(typeProperty, &ctSpec, formPropertyID, &idxDesc, false, &idxSpec);
    AEPutParamDesc(evt, keyDirectObject, &idxSpec);
    AEDisposeDesc(&nullDesc); AEDisposeDesc(&wDesc); AEDisposeDesc(&winSpec);
    AEDisposeDesc(&ctDesc); AEDisposeDesc(&ctSpec); AEDisposeDesc(&idxDesc); AEDisposeDesc(&idxSpec);
}

static void buildCurrentTabIndexEvent(pid_t pid, AppleEvent *evt) {
    buildCurrentTabIndexEventForWindow(pid, 1, evt);
}

static int parseIndexReply(const AppleEvent *reply) {
    SInt32 idx = -1;
    AEGetParamPtr(reply, keyDirectObject, typeSInt32, NULL, &idx, sizeof(idx), NULL);
    return (int)idx;
}

static int aeGetCurrentTabIndexForWindowLockedWithTimeout(int winIdx, double timeoutSec) {
    pid_t pid = lookupSafariPidLocked();
    if (pid <= 0 || winIdx <= 0 || timeoutSec <= 0) return -1;
    AppleEvent evt, reply;
    AEInitializeDesc(&reply);
    buildCurrentTabIndexEventForWindow(pid, winIdx, &evt);
    SInt32 ticks = (SInt32)MAX(1, llround(MIN(5.0, timeoutSec) * 60.0));
    OSStatus err = AESendMessage(&evt, &reply, kAEWaitReply | kAENeverInteract, ticks);
    AEDisposeDesc(&evt);
    int idx = (err == noErr) ? parseIndexReply(&reply) : -1;
    AEDisposeDesc(&reply);
    return idx;
}

static int aeGetCurrentTabIndexForWindowLocked(int winIdx) {
    return aeGetCurrentTabIndexForWindowLockedWithTimeout(winIdx, 5.0);
}

static int aeGetCurrentTabIndexLocked(void) {
    return aeGetCurrentTabIndexForWindowLocked(1);
}

static int aeGetTabCountForWindowLockedWithTimeout(int winIdx, double timeoutSec) {
    pid_t pid = lookupSafariPidLocked();
    if (pid <= 0 || winIdx <= 0 || timeoutSec <= 0) return -1;
    AEAddressDesc addr;
    AEInitializeDesc(&addr);
    if (AECreateDesc(typeKernelProcessID, &pid, sizeof(pid), &addr) != noErr) return -1;
    AppleEvent evt, reply;
    AEInitializeDesc(&evt); AEInitializeDesc(&reply);
    AEDesc nullDesc, wDesc, winSpec;
    AEInitializeDesc(&nullDesc); AEInitializeDesc(&wDesc); AEInitializeDesc(&winSpec);
    SInt32 w = winIdx;
    DescType cls = 'bTab';
    OSStatus bErr = AECreateAppleEvent(kAECoreSuite, kAECountElements, &addr, kAutoGenerateReturnID, kAnyTransactionID, &evt);
    AEDisposeDesc(&addr);
    if (bErr == noErr) bErr = AECreateDesc(typeNull, NULL, 0, &nullDesc);
    if (bErr == noErr) bErr = AECreateDesc(typeSInt32, &w, sizeof(w), &wDesc);
    if (bErr == noErr) bErr = CreateObjSpecifier(cWindow, &nullDesc, formAbsolutePosition, &wDesc, false, &winSpec);
    if (bErr == noErr) bErr = AEPutParamDesc(&evt, keyDirectObject, &winSpec);
    if (bErr == noErr) bErr = AEPutParamPtr(&evt, keyAEObjectClass, typeType, &cls, sizeof(cls));
    AEDisposeDesc(&nullDesc); AEDisposeDesc(&wDesc); AEDisposeDesc(&winSpec);
    SInt32 ticks = (SInt32)MAX(1, llround(MIN(5.0, timeoutSec) * 60.0));
    OSStatus err = (bErr == noErr) ? AESendMessage(&evt, &reply, kAEWaitReply | kAENeverInteract, ticks) : bErr;
    AEDisposeDesc(&evt);
    SInt32 cnt = -1;
    if (err == noErr) {
        if (AEGetParamPtr(&reply, keyDirectObject, typeSInt32, NULL, &cnt, sizeof(cnt), NULL) != noErr) {
            cnt = -1;
        }
    }
    AEDisposeDesc(&reply);
    return (int)cnt;
}

static uint32_t aeGetWindowIdLockedWithTimeout(int winIdx, double timeoutSec) {
    pid_t pid = lookupSafariPidLocked();
    if (pid <= 0 || winIdx <= 0 || timeoutSec <= 0) return 0;
    AEAddressDesc addr;
    AEInitializeDesc(&addr);
    if (AECreateDesc(typeKernelProcessID, &pid, sizeof(pid), &addr) != noErr) return 0;
    AppleEvent evt, reply;
    AEInitializeDesc(&evt); AEInitializeDesc(&reply);
    AEDesc nullDesc, wDesc, winSpec, idDesc, idSpec;
    AEInitializeDesc(&nullDesc); AEInitializeDesc(&wDesc); AEInitializeDesc(&winSpec);
    AEInitializeDesc(&idDesc); AEInitializeDesc(&idSpec);
    SInt32 w = winIdx;
    DescType pId = 'ID  ';
    OSStatus bErr = AECreateAppleEvent(kAECoreSuite, kAEGetData, &addr, kAutoGenerateReturnID, kAnyTransactionID, &evt);
    AEDisposeDesc(&addr);
    if (bErr == noErr) bErr = AECreateDesc(typeNull, NULL, 0, &nullDesc);
    if (bErr == noErr) bErr = AECreateDesc(typeSInt32, &w, sizeof(w), &wDesc);
    if (bErr == noErr) bErr = CreateObjSpecifier(cWindow, &nullDesc, formAbsolutePosition, &wDesc, false, &winSpec);
    if (bErr == noErr) bErr = AECreateDesc(typeType, &pId, sizeof(pId), &idDesc);
    if (bErr == noErr) bErr = CreateObjSpecifier(typeProperty, &winSpec, formPropertyID, &idDesc, false, &idSpec);
    if (bErr == noErr) bErr = AEPutParamDesc(&evt, keyDirectObject, &idSpec);
    AEDisposeDesc(&nullDesc); AEDisposeDesc(&wDesc); AEDisposeDesc(&winSpec);
    AEDisposeDesc(&idDesc); AEDisposeDesc(&idSpec);
    SInt32 ticks = (SInt32)MAX(1, llround(MIN(5.0, timeoutSec) * 60.0));
    OSStatus err = (bErr == noErr) ? AESendMessage(&evt, &reply, kAEWaitReply | kAENeverInteract, ticks) : bErr;
    AEDisposeDesc(&evt);
    SInt32 wid = 0;
    if (err == noErr) {
        if (AEGetParamPtr(&reply, keyDirectObject, typeSInt32, NULL, &wid, sizeof(wid), NULL) != noErr) {
            wid = 0;
        }
    }
    AEDisposeDesc(&reply);
    return wid > 0 ? (uint32_t)wid : 0;
}

static uint32_t aeGetWindowIdLocked(int winIdx) {
    return aeGetWindowIdLockedWithTimeout(winIdx, 5.0);
}

static int aeFindWindowIndexByIdLockedWithTimeout(uint32_t expectedWid, double timeoutSec) {
    pid_t pid = lookupSafariPidLocked();
    if (pid <= 0 || expectedWid == 0 || timeoutSec <= 0) return 0;
    AEAddressDesc addr;
    AEInitializeDesc(&addr);
    if (AECreateDesc(typeKernelProcessID, &pid, sizeof(pid), &addr) != noErr) return 0;
    AppleEvent evt, reply;
    AEInitializeDesc(&evt); AEInitializeDesc(&reply);
    AEDesc nullDesc, allDesc, winsSpec, idDesc, idSpec;
    AEInitializeDesc(&nullDesc); AEInitializeDesc(&allDesc); AEInitializeDesc(&winsSpec);
    AEInitializeDesc(&idDesc); AEInitializeDesc(&idSpec);
    DescType allOrd = kAEAll;
    DescType pId = 'ID  ';
    OSStatus bErr = AECreateAppleEvent(kAECoreSuite, kAEGetData, &addr, kAutoGenerateReturnID, kAnyTransactionID, &evt);
    AEDisposeDesc(&addr);
    if (bErr == noErr) bErr = AECreateDesc(typeNull, NULL, 0, &nullDesc);
    if (bErr == noErr) bErr = AECreateDesc(typeAbsoluteOrdinal, &allOrd, sizeof(allOrd), &allDesc);
    if (bErr == noErr) bErr = CreateObjSpecifier(cWindow, &nullDesc, formAbsolutePosition, &allDesc, false, &winsSpec);
    if (bErr == noErr) bErr = AECreateDesc(typeType, &pId, sizeof(pId), &idDesc);
    if (bErr == noErr) bErr = CreateObjSpecifier(typeProperty, &winsSpec, formPropertyID, &idDesc, false, &idSpec);
    if (bErr == noErr) bErr = AEPutParamDesc(&evt, keyDirectObject, &idSpec);
    AEDisposeDesc(&nullDesc); AEDisposeDesc(&allDesc); AEDisposeDesc(&winsSpec);
    AEDisposeDesc(&idDesc); AEDisposeDesc(&idSpec);
    SInt32 ticks = (SInt32)MAX(1, llround(MIN(5.0, timeoutSec) * 60.0));
    OSStatus err = (bErr == noErr) ? AESendMessage(&evt, &reply, kAEWaitReply | kAENeverInteract, ticks) : bErr;
    AEDisposeDesc(&evt);
    int foundIdx = 0;
    if (err == noErr) {
        AEDesc res;
        AEInitializeDesc(&res);
        if (AEGetParamDesc(&reply, keyDirectObject, typeWildCard, &res) == noErr) {
            if (res.descriptorType == typeAEList) {
                long cnt = 0;
                if (AECountItems(&res, &cnt) == noErr) {
                    for (long i = 1; i <= cnt; i++) {
                        SInt32 wid = 0;
                        if (AEGetNthPtr(&res, i, typeSInt32, NULL, NULL, &wid, sizeof(wid), NULL) == noErr && wid > 0 && (uint32_t)wid == expectedWid) {
                            foundIdx = (int)i;
                            break;
                        }
                    }
                }
            } else {
                SInt32 wid = 0;
                if (AEGetParamPtr(&reply, keyDirectObject, typeSInt32, NULL, &wid, sizeof(wid), NULL) == noErr && wid > 0 && (uint32_t)wid == expectedWid) {
                    foundIdx = 1;
                }
            }
            AEDisposeDesc(&res);
        }
    }
    AEDisposeDesc(&reply);
    return foundIdx;
}

static int aeFindWindowIndexByIdLocked(uint32_t expectedWid) {
    return aeFindWindowIndexByIdLockedWithTimeout(expectedWid, 5.0);
}

// MARK: - Pipelined AppleEvents

// Safari answers one waited-for AppleEvent per display frame (8.3 ms at 120 Hz) but drains everything already queued
// in the same frame. Sending all events before waiting makes N events cost about one frame instead of N.
static const NSUInteger PIPELINE_CHUNK = 64;

typedef OSStatus (^PipelineBuild)(NSUInteger i, pid_t pid, AppleEvent *evt); // disposes *evt itself on failure
typedef void (^PipelineReply)(NSUInteger i, const AppleEvent *reply, OSStatus err);

static void aePipelineChunk(NSRange range, double deadline, PipelineBuild build, PipelineReply onReply) {
    AppleEvent none;
    AEInitializeDesc(&none);
    mach_port_t port = MACH_PORT_NULL;
    if (mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &port) != KERN_SUCCESS) {
        for (NSUInteger i = range.location; i < NSMaxRange(range); i++) onReply(i, &none, memFullErr);
        return;
    }
    mach_port_limits_t limits = { .mpl_qlimit = MACH_PORT_QLIMIT_LARGE };
    (void)mach_port_set_attributes(mach_task_self(), port, MACH_PORT_LIMITS_INFO, (mach_port_info_t)&limits, MACH_PORT_LIMITS_INFO_COUNT);

    // Sends stay serialized on gAEQueue; replies arrive on our own port, so waiting does not block other commands.
    NSMutableDictionary<NSNumber *, NSNumber *> *pending = [NSMutableDictionary dictionary]; // return ID -> index
    dispatch_sync(gAEQueue, ^{
        pid_t pid = lookupSafariPidLocked();
        for (NSUInteger i = range.location; i < NSMaxRange(range); i++) {
            AppleEvent evt;
            double rem = deadline - nowMono();
            OSStatus err = rem <= 0 ? errAETimeout : pid > 0 ? build(i, pid, &evt) : procNotFound;
            if (err == noErr) {
                mach_port_t p = port;
                SInt32 rid = 0;
                err = AEPutAttributePtr(&evt, keyReplyPortAttr, typeMachPort, &p, sizeof(p));
                if (err == noErr) err = AEGetAttributePtr(&evt, keyReturnIDAttr, typeSInt32, NULL, &rid, sizeof(rid), NULL);
                if (err == noErr) err = AESendMessage(&evt, NULL, kAEQueueReply | kAENeverInteract, aeTicksForSeconds(rem, 10.0, 300.0));
                AEDisposeDesc(&evt);
                if (err == noErr) pending[@(rid)] = @(i);
            }
            if (err != noErr) onReply(i, &none, err);
        }
    });

    mach_msg_size_t cap = 64 * 1024;
    mach_msg_header_t *msg = malloc(cap);
    NSUInteger lost = 0; // events whose reply right Safari dropped, e.g. because it quit
    OSStatus leftover = errAETimeout;
    while (msg && pending.count > lost) {
        double rem = deadline - nowMono();
        if (rem <= 0) break;
        kern_return_t kr = mach_msg(msg, MACH_RCV_MSG | MACH_RCV_LARGE | MACH_RCV_TIMEOUT, 0, cap, port,
                                    (mach_msg_timeout_t)MAX(1.0, rem * 1000.0), MACH_PORT_NULL);
        if (kr == MACH_RCV_TOO_LARGE) {
            cap = msg->msgh_size + 1024;
            free(msg);
            msg = malloc(cap);
            continue;
        }
        if (kr != MACH_MSG_SUCCESS) break;
        if (msg->msgh_id == MACH_NOTIFY_SEND_ONCE) { lost++; continue; }
        AppleEvent reply;
        AEInitializeDesc(&reply);
        if (AEDecodeMessage(msg, &reply, NULL) != noErr) continue;
        SInt32 rid = 0;
        NSNumber *idx = nil;
        if (AEGetAttributePtr(&reply, keyReturnIDAttr, typeSInt32, NULL, &rid, sizeof(rid), NULL) == noErr) idx = pending[@(rid)];
        if (idx) {
            [pending removeObjectForKey:@(rid)];
            onReply(idx.unsignedIntegerValue, &reply, noErr);
        }
        AEDisposeDesc(&reply);
    }
    free(msg);
    if (pending.count > 0 && pending.count <= lost) leftover = procNotFound;
    (void)mach_port_mod_refs(mach_task_self(), port, MACH_PORT_RIGHT_RECEIVE, -1);
    for (NSNumber *idx in pending.allValues) onReply(idx.unsignedIntegerValue, &none, leftover);
}

// Calls onReply exactly once per index, on the calling thread or inside gAEQueue while the caller waits.
static void aePipeline(NSUInteger count, double timeoutSec, PipelineBuild build, PipelineReply onReply) {
    double deadline = nowMono() + timeoutSec;
    for (NSUInteger at = 0; at < count; at += PIPELINE_CHUNK) {
        aePipelineChunk(NSMakeRange(at, MIN(PIPELINE_CHUNK, count - at)), deadline, build, onReply);
    }
}

// URLs, titles (when names != NULL) and the active tab index in one pipelined round.
static BOOL aeListTabsTimeout(NSArray **urls, NSArray **names, int *activeIdx, double timeoutSec, NSString **errOut) {
    __block NSArray *u = nil, *n = nil;
    __block int idx = -1;
    __block NSString *firstErr = nil;
    BOOL wantNames = names != NULL;
    double tmo = timeoutSec > 0.001 ? timeoutSec : 0.001;
    aePipeline(wantNames ? 3 : 2, tmo, ^OSStatus(NSUInteger i, pid_t pid, AppleEvent *evt) {
        if (i == 1) buildCurrentTabIndexEvent(pid, evt);
        else buildAllTabsPropEvent(pid, i == 0 ? 'pURL' : 'pnam', evt);
        return noErr;
    }, ^(NSUInteger i, const AppleEvent *reply, OSStatus err) {
        NSString *e = aeExtractReplyError(reply, err);
        if (i == 1) {
            if (!e) idx = parseIndexReply(reply);
        } else if (e) {
            if (!firstErr) firstErr = e;
        } else if (i == 0) {
            u = parseAllTabsPropReply(reply);
        } else {
            n = parseAllTabsPropReply(reply);
        }
    });
    if (firstErr) {
        if (errOut) *errOut = firstErr;
        return NO;
    }
    *urls = u;
    if (wantNames) *names = n;
    *activeIdx = idx;
    return YES;
}

static BOOL aeListTabs(NSArray **urls, NSArray **names, int *activeIdx, NSString **errOut) {
    return aeListTabsTimeout(urls, names, activeIdx, 10.0, errOut);
}

static NSString *aeGetTabPropLockedWithTimeout(int winIdx, int tabIdx, DescType propCode, double timeoutSec) {
    pid_t pid = lookupSafariPidLocked();
    if (pid <= 0) return @"";
    AEAddressDesc addr;
    AECreateDesc(typeKernelProcessID, &pid, sizeof(pid), &addr);
    AppleEvent evt, reply;
    AEInitializeDesc(&reply);
    AECreateAppleEvent(kAECoreSuite, kAEGetData, &addr, kAutoGenerateReturnID, kAnyTransactionID, &evt);
    AEDisposeDesc(&addr);

    AEDesc tabSpec, propDesc, propSpec;
    if (makeTabSpecifier(winIdx, tabIdx, &tabSpec) != noErr) {
        AEDisposeDesc(&evt);
        return @"";
    }
    AECreateDesc(typeType, &propCode, sizeof(propCode), &propDesc);
    CreateObjSpecifier(typeProperty, &tabSpec, formPropertyID, &propDesc, false, &propSpec);
    AEPutParamDesc(&evt, keyDirectObject, &propSpec);
    AEDisposeDesc(&tabSpec); AEDisposeDesc(&propDesc); AEDisposeDesc(&propSpec);

    long ticks = aeTicksForSeconds(timeoutSec, 5.0, 5.0);
    OSStatus err = AESendMessage(&evt, &reply, kAEWaitReply | kAENeverInteract, ticks);
    AEDisposeDesc(&evt);
    NSString *out = @"";
    if (err == noErr) {
        AEDesc res;
        if (AEGetParamDesc(&reply, keyDirectObject, typeWildCard, &res) == noErr) {
            out = aeDescToString(&res);
            AEDisposeDesc(&res);
        }
    }
    AEDisposeDesc(&reply);
    return out;
}

static NSString *aeGetTabPropLocked(int winIdx, int tabIdx, DescType propCode) {
    return aeGetTabPropLockedWithTimeout(winIdx, tabIdx, propCode, 5.0);
}

static BOOL aeActivateSafariLocked(NSString **errOut) {
    pid_t pid = lookupSafariPidLocked();
    if (pid <= 0) {
        if (errOut) *errOut = @"Safari is not running.";
        return NO;
    }
    AEAddressDesc addr;
    AEInitializeDesc(&addr);
    if (AECreateDesc(typeKernelProcessID, &pid, sizeof(pid), &addr) != noErr) {
        if (errOut) *errOut = @"Failed to create Safari AE address.";
        return NO;
    }
    AppleEvent actEvt, actReply;
    AEInitializeDesc(&actEvt);
    AEInitializeDesc(&actReply);
    OSStatus aErr = AECreateAppleEvent('misc', 'actv', &addr, kAutoGenerateReturnID, kAnyTransactionID, &actEvt);
    AEDisposeDesc(&addr);
    if (aErr == noErr) aErr = AESendMessage(&actEvt, &actReply, kAEWaitReply | kAENeverInteract, 300);
    AEDisposeDesc(&actEvt);
    NSString *actErrStr = aeExtractReplyError(&actReply, aErr);
    AEDisposeDesc(&actReply);
    if (actErrStr) {
        if (errOut) *errOut = actErrStr;
        return NO;
    }
    return YES;
}

// Switch current tab inside Safari window winIdx WITHOUT sending 'misc'/'actv' (keeps Safari in background).
static BOOL aeSelectTabLocked(int winIdx, int tabIdx, NSString **errOut) {
    pid_t pid = lookupSafariPidLocked();
    if (pid <= 0) {
        if (errOut) *errOut = @"Safari is not running.";
        return NO;
    }
    if (tabIdx <= 0) return YES;
    AEAddressDesc addr;
    AEInitializeDesc(&addr);
    if (AECreateDesc(typeKernelProcessID, &pid, sizeof(pid), &addr) != noErr) {
        if (errOut) *errOut = @"Failed to create Safari AE address.";
        return NO;
    }
    AppleEvent setEvt, setReply;
    AEInitializeDesc(&setEvt);
    AEInitializeDesc(&setReply);
    AEDesc nullDesc, wDesc, winSpec, ctDesc, ctSpec, tabSpec;
    AEInitializeDesc(&nullDesc); AEInitializeDesc(&wDesc); AEInitializeDesc(&winSpec);
    AEInitializeDesc(&ctDesc); AEInitializeDesc(&ctSpec); AEInitializeDesc(&tabSpec);
    SInt32 w = winIdx;
    DescType ct = 'cTab';
    OSStatus bErr = AECreateAppleEvent(kAECoreSuite, kAESetData, &addr, kAutoGenerateReturnID, kAnyTransactionID, &setEvt);
    AEDisposeDesc(&addr);
    if (bErr == noErr) bErr = AECreateDesc(typeNull, NULL, 0, &nullDesc);
    if (bErr == noErr) bErr = AECreateDesc(typeSInt32, &w, sizeof(w), &wDesc);
    if (bErr == noErr) bErr = CreateObjSpecifier(cWindow, &nullDesc, formAbsolutePosition, &wDesc, false, &winSpec);
    if (bErr == noErr) bErr = AECreateDesc(typeType, &ct, sizeof(ct), &ctDesc);
    if (bErr == noErr) bErr = CreateObjSpecifier(typeProperty, &winSpec, formPropertyID, &ctDesc, false, &ctSpec);
    if (bErr == noErr) bErr = makeTabSpecifier(winIdx, tabIdx, &tabSpec);
    if (bErr == noErr) bErr = AEPutParamDesc(&setEvt, keyDirectObject, &ctSpec);
    if (bErr == noErr) bErr = AEPutParamDesc(&setEvt, keyAEData, &tabSpec);
    AEDisposeDesc(&nullDesc); AEDisposeDesc(&wDesc); AEDisposeDesc(&winSpec);
    AEDisposeDesc(&ctDesc); AEDisposeDesc(&ctSpec); AEDisposeDesc(&tabSpec);
    OSStatus err = (bErr == noErr) ? AESendMessage(&setEvt, &setReply, kAEWaitReply | kAENeverInteract, 300) : bErr;
    AEDisposeDesc(&setEvt);
    NSString *rErr = aeExtractReplyError(&setReply, err);
    AEDisposeDesc(&setReply);
    if (rErr) {
        if (errOut) *errOut = rErr;
        return NO;
    }
    if (winIdx == 1) {
        [gStateLock lock];
        gActiveTabIdx = tabIdx;
        gActiveTabUrl = nil;
        gActiveTabAt = 0;
        [gStateLock unlock];
    }
    return YES;
}

static BOOL aeFocusTabLocked(int winIdx, int tabIdx, NSString **errOut) {
    if (!aeSelectTabLocked(winIdx, tabIdx, errOut)) return NO;
    return aeActivateSafariLocked(errOut);
}

static BOOL aeSetTabURLLocked(int winIdx, int tabIdx, NSString *url, double timeoutSec, NSString **errOut) {
    pid_t pid = lookupSafariPidLocked();
    if (pid <= 0) {
        if (errOut) *errOut = @"Safari is not running.";
        return NO;
    }
    AEAddressDesc addr; AppleEvent evt, reply; AEDesc tabSpec, propDesc, propSpec;
    AEInitializeDesc(&addr); AEInitializeDesc(&evt); AEInitializeDesc(&reply);
    AEInitializeDesc(&tabSpec); AEInitializeDesc(&propDesc); AEInitializeDesc(&propSpec);
    DescType pUrl = 'pURL';
    NSData *uData = [url dataUsingEncoding:NSUTF8StringEncoding];
    OSStatus bErr = AECreateDesc(typeKernelProcessID, &pid, sizeof(pid), &addr);
    if (bErr == noErr) bErr = AECreateAppleEvent(kAECoreSuite, kAESetData, &addr, kAutoGenerateReturnID, kAnyTransactionID, &evt);
    AEDisposeDesc(&addr);
    if (bErr == noErr) bErr = makeTabSpecifier(winIdx, tabIdx, &tabSpec);
    if (bErr == noErr) bErr = AECreateDesc(typeType, &pUrl, sizeof(pUrl), &propDesc);
    if (bErr == noErr) bErr = CreateObjSpecifier(typeProperty, &tabSpec, formPropertyID, &propDesc, false, &propSpec);
    if (bErr == noErr) bErr = AEPutParamDesc(&evt, keyDirectObject, &propSpec);
    if (bErr == noErr) bErr = AEPutParamPtr(&evt, keyAEData, typeUTF8Text, uData.bytes, (Size)uData.length);
    AEDisposeDesc(&tabSpec); AEDisposeDesc(&propDesc); AEDisposeDesc(&propSpec);

    long ticks = aeTicksForSeconds(timeoutSec, 5.0, 10.0);
    OSStatus err = (bErr == noErr) ? AESendMessage(&evt, &reply, kAEWaitReply | kAENeverInteract, ticks) : bErr;
    AEDisposeDesc(&evt);
    NSString *rErr = aeExtractReplyError(&reply, err);
    AEDisposeDesc(&reply);
    if (rErr) {
        if (errOut) *errOut = rErr;
        return NO;
    }
    return YES;
}

static BOOL aeCloseTabLocked(int winIdx, int tabIdx, NSString **errOut) {
    pid_t pid = lookupSafariPidLocked();
    if (pid <= 0) {
        if (errOut) *errOut = @"Safari is not running.";
        return NO;
    }
    AEAddressDesc addr; AppleEvent evt, reply; AEDesc tabSpec;
    AEInitializeDesc(&addr); AEInitializeDesc(&evt); AEInitializeDesc(&reply); AEInitializeDesc(&tabSpec);
    OSStatus bErr = AECreateDesc(typeKernelProcessID, &pid, sizeof(pid), &addr);
    if (bErr == noErr) bErr = AECreateAppleEvent(kAECoreSuite, kAEClose, &addr, kAutoGenerateReturnID, kAnyTransactionID, &evt);
    AEDisposeDesc(&addr);
    if (bErr == noErr) bErr = makeTabSpecifier(winIdx, tabIdx, &tabSpec);
    if (bErr == noErr) bErr = AEPutParamDesc(&evt, keyDirectObject, &tabSpec);
    AEDisposeDesc(&tabSpec);

    OSStatus err = (bErr == noErr) ? AESendMessage(&evt, &reply, kAEWaitReply | kAENeverInteract, 300) : bErr;
    AEDisposeDesc(&evt);
    NSString *rErr = aeExtractReplyError(&reply, err);
    AEDisposeDesc(&reply);
    if (rErr) {
        if (errOut) *errOut = rErr;
        return NO;
    }
    return YES;
}

// Launch Safari OFF gAEQueue and reap child (M6)
static BOOL ensureSafariLaunchedOffQueue(NSString **errOut) {
    __block pid_t pid = 0;
    dispatch_sync(gAEQueue, ^{ pid = lookupSafariPidLocked(); });
    if (pid > 0) return YES;

    pid_t child = 0;
    char *argv[] = {(char *)"/usr/bin/open", (char *)"-ga", (char *)"Safari", NULL};
    int sp = posix_spawn(&child, "/usr/bin/open", NULL, NULL, argv, environ);
    if (sp != 0) {
        if (errOut) *errOut = [NSString stringWithFormat:@"Failed to spawn /usr/bin/open (%d).", sp];
        return NO;
    }
    int status = 0;
    while (waitpid(child, &status, 0) < 0 && errno == EINTR) {}
    for (int i = 0; i < 40 && pid <= 0; i++) {
        usleep(50000);
        dispatch_sync(gAEQueue, ^{ pid = lookupSafariPidLocked(); });
    }
    if (pid <= 0) {
        if (errOut) *errOut = @"Failed to launch Safari.";
        return NO;
    }
    return YES;
}

static BOOL aeOpenTabLocked(NSString *url, BOOL activate, int *outWin, int *outTab, NSString **errOut) {
    pid_t pid = lookupSafariPidLocked();
    if (pid <= 0) {
        if (errOut) *errOut = @"Safari is not running.";
        return NO;
    }

    NSArray *urls = aeGetAllTabPropLocked('pURL', nil);
    AEAddressDesc addr;
    AECreateDesc(typeKernelProcessID, &pid, sizeof(pid), &addr);

    AppleEvent evt, reply;
    AEInitializeDesc(&reply);
    AECreateAppleEvent(kAECoreSuite, kAECreateElement, &addr, kAutoGenerateReturnID, kAnyTransactionID, &evt);

    AERecord props;
    AECreateList(NULL, 0, true, &props);
    NSData *uData = [url dataUsingEncoding:NSUTF8StringEncoding];
    AEPutKeyPtr(&props, 'pURL', typeUTF8Text, uData.bytes, (Size)uData.length);
    AEPutParamDesc(&evt, keyAEPropData, &props);
    AEDisposeDesc(&props);

    if (!urls || urls.count == 0) {
        DescType docClass = cDocument;
        AEPutParamPtr(&evt, keyAEObjectClass, typeType, &docClass, sizeof(docClass));
        OSStatus err = AESendMessage(&evt, &reply, kAEWaitReply | kAENeverInteract, 600);
        AEDisposeDesc(&evt);
        NSString *rErr = aeExtractReplyError(&reply, err);
        AEDisposeDesc(&reply);
        AEDisposeDesc(&addr);
        if (rErr) {
            if (errOut) *errOut = rErr;
            return NO;
        }
        *outWin = 1;
        *outTab = 1;
        if (activate) {
            NSString *fErr = nil;
            if (!aeFocusTabLocked(1, 1, &fErr)) {
                if (errOut) *errOut = [NSString stringWithFormat:@"Opened tab 1:1 but failed to activate Safari: %@", fErr ?: @"unknown error"];
                return NO;
            }
        }
        return YES;
    }

    DescType tabClass = 'bTab';
    AEPutParamPtr(&evt, keyAEObjectClass, typeType, &tabClass, sizeof(tabClass));

    // Insertion location: at end of tabs of window 1
    AEDesc nullDesc, w1Desc, win1, insLoc;
    AECreateDesc(typeNull, NULL, 0, &nullDesc);
    SInt32 one = 1;
    AECreateDesc(typeSInt32, &one, sizeof(one), &w1Desc);
    CreateObjSpecifier(cWindow, &nullDesc, formAbsolutePosition, &w1Desc, false, &win1);
    AERecord locRec;
    AECreateList(NULL, 0, true, &locRec);
    AEPutKeyDesc(&locRec, keyAEObject, &win1);
    DescType endPos = kAEEnd;
    AEPutKeyPtr(&locRec, keyAEPosition, typeEnumerated, &endPos, sizeof(endPos));
    AECoerceDesc(&locRec, typeInsertionLoc, &insLoc);
    AEPutParamDesc(&evt, keyAEInsertHere, &insLoc);
    AEDisposeDesc(&nullDesc); AEDisposeDesc(&w1Desc); AEDisposeDesc(&win1);
    AEDisposeDesc(&locRec); AEDisposeDesc(&insLoc);

    OSStatus err = AESendMessage(&evt, &reply, kAEWaitReply | kAENeverInteract, 600);
    AEDisposeDesc(&evt);
    NSString *rErr = aeExtractReplyError(&reply, err);
    AEDisposeDesc(&reply);
    AEDisposeDesc(&addr);
    if (rErr) {
        if (errOut) *errOut = rErr;
        return NO;
    }

    NSUInteger prevCount = [urls[0] count];
    *outWin = 1;
    *outTab = (int)prevCount + 1;
    if (activate) {
        NSString *fErr = nil;
        if (!aeFocusTabLocked(1, *outTab, &fErr)) {
            if (errOut) *errOut = [NSString stringWithFormat:@"Opened tab 1:%d but failed to activate Safari: %@", *outTab, fErr ?: @"unknown error"];
            return NO;
        }
    }
    return YES;
}

// MARK: - High-level Tab Listing & Resolution with Speculative Cache

static void updateKnownTabsFromArrays(NSArray *urls, NSArray *names, int activeIdx) {
    if (!urls) return;
    NSMutableArray *known = [NSMutableArray array];
    NSString *actUrl = nil;
    NSUInteger wCount = MAX(urls.count, names ? names.count : 0);
    for (NSUInteger w = 0; w < wCount; w++) {
        NSArray *wu = w < urls.count ? urls[w] : @[];
        NSArray *wn = (names && w < names.count) ? names[w] : @[];
        NSUInteger tCount = MAX(wu.count, wn.count);
        for (NSUInteger t = 0; t < tCount; t++) {
            NSString *u = t < wu.count ? wu[t] : @"";
            NSString *n = t < wn.count ? wn[t] : @"";
            int idx = (int)t + 1;
            if (w == 0 && idx == activeIdx && u.length > 0) actUrl = u;
            [known addObject:@{
                @"win": @((int)w + 1),
                @"tab": @(idx),
                @"url": u ?: @"",
                @"title": n ?: @"",
            }];
        }
    }
    [gStateLock lock];
    gKnownTabs = [known copy];
    if (activeIdx > 0 && actUrl.length > 0) {
        gActiveTabIdx = activeIdx;
        gActiveTabUrl = [actUrl copy];
        gActiveTabAt = nowMono();
    }
    [gStateLock unlock];
}

static NSDictionary *lookupSpeculativeTab(NSString *needleLower) {
    if (!needleLower || needleLower.length == 0) return nil;
    NSDictionary *hit = nil;
    [gStateLock lock];
    hit = gTabCache[needleLower];
    if (!hit && gKnownTabs.count > 0) {
        for (NSDictionary *t in gKnownTabs) {
            NSString *u = t[@"url"] ?: @"";
            if ([u.lowercaseString containsString:needleLower]) {
                hit = @{@"win": t[@"win"], @"tab": t[@"tab"], @"matchType": @"url", @"url": u};
                break;
            }
        }
        if (!hit) {
            for (NSDictionary *t in gKnownTabs) {
                NSString *n = t[@"title"] ?: @"";
                if (n.length > 0 && [n.lowercaseString containsString:needleLower]) {
                    hit = @{@"win": t[@"win"], @"tab": t[@"tab"], @"matchType": @"title", @"url": t[@"url"] ?: @""};
                    break;
                }
            }
        }
    }
    [gStateLock unlock];
    return hit;
}

static NSString *runtimeTabKey(int w, int t, NSString *url) {
    return [NSString stringWithFormat:@"%d:%d|%@", w, t, url ?: @""];
}

static BOOL isRuntimeLikelyLoaded(int w, int t, NSString *url) {
    NSString *key = runtimeTabKey(w, t, url);
    [gStateLock lock];
    BOOL yes = [gRuntimeLoadedTabs containsObject:key];
    [gStateLock unlock];
    return yes;
}

static void markRuntimeLoaded(int w, int t, NSString *url) {
    NSString *key = runtimeTabKey(w, t, url);
    [gStateLock lock];
    if (gRuntimeLoadedTabs.count >= 256 && ![gRuntimeLoadedTabs containsObject:key]) [gRuntimeLoadedTabs removeAllObjects];
    [gRuntimeLoadedTabs addObject:key];
    [gStateLock unlock];
}

static void clearRuntimeLoadedForTab(int w, int t) {
    NSString *prefix = [NSString stringWithFormat:@"%d:%d|", w, t];
    [gStateLock lock];
    for (NSString *k in [gRuntimeLoadedTabs.allObjects copy]) {
        if ([k hasPrefix:prefix]) [gRuntimeLoadedTabs removeObject:k];
    }
    [gStateLock unlock];
}

static int resolveActiveTabIndexCachedDeadline(NSString *observedUrl, int winIdx, double absDeadline, BOOL *outTimedOut) {
    if (outTimedOut) *outTimedOut = NO;
    // G4: Check deadline BEFORE cache lookup AND after queue dispatch so expired batches always return BATCH_TIMEOUT.
    if (absDeadline - nowMono() <= 0) {
        if (outTimedOut) *outTimedOut = YES;
        return 1;
    }
    if (winIdx == 1 && observedUrl.length > 0) {
        [gStateLock lock];
        BOOL fresh = (gActiveTabIdx > 0 && gActiveTabUrl.length > 0 &&
                      [gActiveTabUrl isEqualToString:observedUrl] &&
                      (nowMono() - gActiveTabAt) < 1.5);
        int cachedIdx = gActiveTabIdx;
        [gStateLock unlock];
        if (fresh) return cachedIdx;
    }
    __block int idx = -1;
    __block BOOL expired = NO;
    dispatch_sync(gAEQueue, ^{
        double qRem = absDeadline - nowMono();
        if (qRem <= 0) { expired = YES; return; }
        idx = aeGetCurrentTabIndexForWindowLockedWithTimeout(winIdx > 0 ? winIdx : 1, qRem);
        if (nowMono() >= absDeadline) expired = YES;
    });
    if (expired || nowMono() >= absDeadline) {
        if (outTimedOut) *outTimedOut = YES;
        return 1;
    }
    if (idx <= 0) return 1;
    if (winIdx == 1 && observedUrl.length > 0) {
        [gStateLock lock];
        gActiveTabIdx = idx;
        gActiveTabUrl = [observedUrl copy];
        gActiveTabAt = nowMono();
        [gStateLock unlock];
    }
    return idx;
}

static int resolveActiveTabIndexCached(NSString *observedUrl) {
    return resolveActiveTabIndexCachedDeadline(observedUrl, 1, nowMono() + 5.0, NULL);
}

static NSArray<NSDictionary *> *listTabsSync(NSString *needle, NSString **errOut) {
    NSArray *urls = nil, *names = nil;
    int activeIdx = -1;
    if (!aeListTabs(&urls, &names, &activeIdx, errOut)) return nil;
    updateKnownTabsFromArrays(urls, names, activeIdx);
    NSString *q = (needle ?: @"").lowercaseString;
    NSMutableArray *out = [NSMutableArray array];
    NSUInteger wCount = MAX(urls.count, names.count);
    for (NSUInteger w = 0; w < wCount; w++) {
        NSArray *wu = w < urls.count ? urls[w] : @[];
        NSArray *wn = w < names.count ? names[w] : @[];
        NSUInteger tCount = MAX(wu.count, wn.count);
        for (NSUInteger t = 0; t < tCount; t++) {
            NSString *u = t < wu.count ? wu[t] : @"";
            NSString *n = t < wn.count ? wn[t] : @"";
            int idx = (int)t + 1;
            BOOL isActive = (w == 0 && idx == activeIdx);
            if (q.length == 0 || [u.lowercaseString containsString:q] || [n.lowercaseString containsString:q]) {
                [out addObject:@{
                    @"window": @((int)w + 1),
                    @"tab": @(idx),
                    @"active": @(isActive),
                    @"url": u,
                    @"title": n,
                }];
            }
        }
    }
    return out;
}

typedef struct {
    int win;
    int tab; // 0 = current tab of win
    BOOL isNeedle;
    BOOL valid;
} TabTarget;

static BOOL parseFixedTarget(NSString *target, TabTarget *out) {
    if (!target || target.length == 0) {
        out->win = 0;
        out->tab = 0;
        out->isNeedle = NO;
        out->valid = NO;
        return NO;
    }
    if ([target isEqualToString:@"active"]) {
        out->win = 1;
        out->tab = 0;
        out->isNeedle = NO;
        out->valid = YES;
        return YES;
    }
    NSRange colon = [target rangeOfString:@":"];
    if (colon.location != NSNotFound && colon.location > 0 && colon.location + 1 < target.length) {
        NSString *ws = [target substringToIndex:colon.location];
        NSString *ts = [target substringFromIndex:colon.location + 1];
        NSCharacterSet *nonDigits = [[NSCharacterSet decimalDigitCharacterSet] invertedSet];
        if ([ws rangeOfCharacterFromSet:nonDigits].location == NSNotFound &&
            [ts rangeOfCharacterFromSet:nonDigits].location == NSNotFound) {
            out->win = (ws.length <= 6) ? ws.intValue : 0;
            out->tab = (ts.length <= 6) ? ts.intValue : 0;
            out->isNeedle = NO;
            out->valid = (ws.length <= 6 && ts.length <= 6 && out->win >= 1 && out->tab >= 1);
            return out->valid;
        }
    }
    out->win = 0;
    out->tab = 0;
    out->isNeedle = YES;
    out->valid = NO;
    return NO;
}

static BOOL isInvalidFixedTarget(const TabTarget *tt) {
    return !tt->valid && !tt->isNeedle;
}

static NSString *invalidFixedTargetError(NSString *target) {
    return [NSString stringWithFormat:@"Invalid window:tab target '%@' (window and tab indices must be >= 1).", target ?: @""];
}

// Fast needle resolution: checks URLs first (1 AE!) and fetches titles ONLY if no URL matched!
// M1: Honors optional absDeadline (>0) across both URL and title AppleEvents.
static BOOL resolveNeedleSyncDeadline(NSString *target, double absDeadline, int *outWin, int *outTab, NSString **outUrl, NSString **outTitle, NSString **outMatchType, NSString **errOut) {
    if (!target || target.length == 0) {
        if (errOut) *errOut = @"Empty tab target is not allowed.";
        return NO;
    }
    NSString *needle = target.lowercaseString;
    __block int foundW = 0, foundT = 0;
    __block NSString *foundU = @"", *foundTitle = @"", *matchType = @"url";
    __block NSString *err = nil;

    __block NSArray *scannedUrls = nil;
    __block NSArray *scannedNames = nil;

    dispatch_sync(gAEQueue, ^{
        double r1 = (absDeadline > 0) ? (absDeadline - nowMono()) : 10.0;
        if (absDeadline > 0 && r1 <= 0) {
            err = @"Deadline exceeded before tab resolution.";
            return;
        }
        NSArray *urls = aeGetAllTabPropLockedWithTimeout('pURL', r1, &err);
        if (err) return;
        scannedUrls = urls;
        for (NSUInteger w = 0; w < urls.count; w++) {
            NSArray *wu = urls[w];
            for (NSUInteger t = 0; t < wu.count; t++) {
                NSString *u = wu[t];
                if ([u.lowercaseString containsString:needle]) {
                    foundW = (int)w + 1;
                    foundT = (int)t + 1;
                    foundU = u;
                    matchType = @"url";
                    return;
                }
            }
        }
        // No URL match: fall back to title search (1 extra AE, bounded by remaining deadline!)
        double r2 = (absDeadline > 0) ? (absDeadline - nowMono()) : 10.0;
        if (absDeadline > 0 && r2 <= 0) {
            err = @"Deadline exceeded before tab title resolution.";
            return;
        }
        NSArray *names = aeGetAllTabPropLockedWithTimeout('pnam', r2, &err);
        if (err) return;
        scannedNames = names;
        for (NSUInteger w = 0; w < names.count; w++) {
            NSArray *wn = names[w];
            for (NSUInteger t = 0; t < wn.count; t++) {
                NSString *n = wn[t];
                if ([n.lowercaseString containsString:needle]) {
                    foundW = (int)w + 1;
                    foundT = (int)t + 1;
                    foundTitle = n;
                    matchType = @"title";
                    if (w < urls.count && t < [urls[w] count]) foundU = urls[w][t];
                    return;
                }
            }
        }
    });

    if (scannedUrls) {
        updateKnownTabsFromArrays(scannedUrls, scannedNames, -1);
    }

    if (err) {
        if (errOut) *errOut = err;
        return NO;
    }
    if (foundW > 0 && foundT > 0) {
        [gStateLock lock];
        putTabCacheEntry(needle, @{@"win": @(foundW), @"tab": @(foundT), @"matchType": matchType, @"url": foundU ?: @""});
        [gStateLock unlock];
        *outWin = foundW;
        *outTab = foundT;
        if (outUrl) *outUrl = foundU;
        if (outTitle) *outTitle = foundTitle;
        if (outMatchType) *outMatchType = matchType;
        return YES;
    }
    if (errOut) *errOut = [NSString stringWithFormat:@"No open Safari tab matches: %@", target];
    return NO;
}

static BOOL resolveNeedleSync(NSString *target, int *outWin, int *outTab, NSString **outUrl, NSString **outTitle, NSString **outMatchType, NSString **errOut) {
    return resolveNeedleSyncDeadline(target, 0, outWin, outTab, outUrl, outTitle, outMatchType, errOut);
}

static void invalidateTabCache(void) {
    [gStateLock lock];
    [gTabCache removeAllObjects];
    gKnownTabs = nil;
    [gRuntimeLoadedTabs removeAllObjects];
    gActiveTabIdx = -1;
    gActiveTabUrl = nil;
    gActiveTabAt = 0;
    [gStateLock unlock];
}

static BOOL isBlankBrowserUrl(NSString *url) {
    if (!url || url.length == 0) return YES;
    NSString *lc = url.lowercaseString;
    return [lc isEqualToString:@"about:blank"] ||
           [lc isEqualToString:@"favorites://"] ||
           [lc isEqualToString:@"topsites://"];
}

// WHATWG bare-host canonicalization ("https://example.com" -> "https://example.com/")
// so Safari's provisional pURL matches WebKit's committed location.href.
static NSString *canonicalizeBrowserUrl(NSString *url) {
    if (!url || url.length == 0) return @"";
    NSURLComponents *c = [NSURLComponents componentsWithString:url];
    if (!c) return url;
    NSString *scheme = c.scheme.lowercaseString;
    if (([scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"]) &&
        c.host.length > 0 && c.path.length == 0) {
        c.path = @"/";
        return c.string ?: url;
    }
    return url;
}

static NSString *buildUrlEqualsExpr(NSString *expectedUrl) {
    NSString *canon = canonicalizeBrowserUrl(expectedUrl);
    if (canon.length > 0 && ![canon isEqualToString:expectedUrl]) {
        return [NSString stringWithFormat:@"(location.href === %@ || location.href === %@)",
            jsonStringLiteral(expectedUrl), jsonStringLiteral(canon)];
    }
    return [NSString stringWithFormat:@"location.href === %@", jsonStringLiteral(expectedUrl)];
}

// Builds a JS predicate that verifies exact matchType (URL match NEVER accepts title!) and optional expectedUrl.
static NSString *buildTabVerifyExpr(NSString *needle, NSString *matchType, NSString *expectedUrl, BOOL strictUrl) {
    NSString *pred = [matchType isEqualToString:@"title"]
        ? [NSString stringWithFormat:@"document.title.toLowerCase().includes(%@)", jsonStringLiteral(needle)]
        : [NSString stringWithFormat:@"location.href.toLowerCase().includes(%@)", jsonStringLiteral(needle)];
    if (strictUrl && expectedUrl.length > 0) {
        pred = [NSString stringWithFormat:@"(%@ && %@)", pred, buildUrlEqualsExpr(expectedUrl)];
    }
    return pred;
}

static BOOL safariPendingNavMatches(NSString *curPUrl, NSString *expectedUrl, NSString *needleLower) {
    if (isBlankBrowserUrl(curPUrl)) return NO;
    if (expectedUrl.length > 0) {
        if ([curPUrl isEqualToString:expectedUrl]) return YES;
        if ([canonicalizeBrowserUrl(curPUrl) isEqualToString:canonicalizeBrowserUrl(expectedUrl)]) return YES;
    }
    if (needleLower.length > 0 && [curPUrl.lowercaseString containsString:needleLower]) {
        return YES;
    }
    return (expectedUrl.length == 0 && needleLower.length == 0);
}

// Resolve a fixed or needle target AND return a JS verification predicate for needle targets (H3 + M1).
static BOOL resolveTargetVerifiedDeadlineEx(NSString *target, double absDeadline, int *outWin, int *outTab, NSString **outVerifyExpr, NSString **outExpectedUrl, NSString **outMatchType, NSString **errOut, int *errCode) {
    if (!target || target.length == 0) {
        if (errOut) *errOut = @"Empty tab target is not allowed. Use \"active\", \"W:T\", or a URL/title substring.";
        if (errCode) *errCode = 1;
        return NO;
    }
    TabTarget tt;
    if (parseFixedTarget(target, &tt)) {
        *outWin = tt.win;
        *outTab = tt.tab;
        if (outVerifyExpr) *outVerifyExpr = nil;
        if (outExpectedUrl) *outExpectedUrl = nil;
        if (outMatchType) *outMatchType = nil;
        return YES;
    }
    if (isInvalidFixedTarget(&tt)) {
        if (errOut) *errOut = invalidFixedTargetError(target);
        if (errCode) *errCode = 1;
        return NO;
    }
    NSString *url = nil, *mType = nil;
    if (resolveNeedleSyncDeadline(target, absDeadline, outWin, outTab, &url, nil, &mType, errOut)) {
        if (outExpectedUrl) *outExpectedUrl = url;
        if (outMatchType) *outMatchType = mType ?: @"url";
        if (outVerifyExpr) {
            *outVerifyExpr = buildTabVerifyExpr(target.lowercaseString, mType ?: @"url", url, YES);
        }
        return YES;
    }
    if (errCode) *errCode = 2;
    return NO;
}

static BOOL resolveTargetVerified(NSString *target, int *outWin, int *outTab, NSString **outVerifyExpr, NSString **outExpectedUrl, NSString **errOut, int *errCode) {
    return resolveTargetVerifiedDeadlineEx(target, 0, outWin, outTab, outVerifyExpr, outExpectedUrl, nil, errOut, errCode);
}

static BOOL resolveTargetConcrete(NSString *target, int *outWin, int *outTab, NSString **errOut, int *errCode) {
    return resolveTargetVerified(target, outWin, outTab, nil, nil, errOut, errCode);
}

static BOOL startsWithStrictDirective(NSString *js) {
    NSString *trimmed = [js stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return [trimmed hasPrefix:@"'use strict'"] || [trimmed hasPrefix:@"\"use strict\""];
}

static NSString *runtimeReadyExpr(void) {
    return [NSString stringWithFormat:@"window.__sctl&&window.__sctl.v===7&&window.__sctl.build===%@", jsonStringLiteral(gRuntimeBuild)];
}

static NSString *runtimeBootPrefix(void) {
    return [NSString stringWithFormat:@"window.__sctlWantedBuild=%@;\n%@", jsonStringLiteral(gRuntimeBuild), gRuntimeJS];
}

static int acquireOsInputLock(NSString **errOut);
static void releaseOsInputLock(int fd);

static NSString *aeRunJSOnTabSyncEx(int winIdx, int tabIdx, NSString *js, BOOL activate, double timeoutSec, NSString **errOut, int *errCode, OSStatus *osErrOut) {
    double deadline = nowMono() + (timeoutSec > 0 ? timeoutSec : 15.0);
    int lockFd = -1;
    if (activate) {
        NSString *lockErr = nil;
        lockFd = acquireOsInputLock(&lockErr);
        if (lockFd < 0) {
            if (errOut) *errOut = lockErr ?: @"Failed to acquire OS input lock for tab activation";
            if (errCode) *errCode = 2;
            if (osErrOut) *osErrOut = noErr;
            return nil;
        }
    }
    __block NSString *res = nil;
    __block NSString *err = nil;
    __block OSStatus osErr = noErr;
    dispatch_sync(gAEQueue, ^{
        double rem = deadline - nowMono();
        if (rem <= 0) {
            err = @"Deadline exceeded while waiting for Safari AppleEvent queue.";
            osErr = errAETimeout;
            return;
        }
        if (activate) {
            if (!aeFocusTabLocked(winIdx, tabIdx, &err)) {
                return;
            }
            rem = deadline - nowMono();
            if (rem <= 0) {
                err = @"Deadline exceeded after activating Safari tab.";
                osErr = errAETimeout;
                return;
            }
        }
        res = aeDoJSLocked(winIdx, tabIdx, js, rem, &err, &osErr);
    });
    if (lockFd >= 0) releaseOsInputLock(lockFd);
    if (osErrOut) *osErrOut = osErr;
    if (err) {
        if (errOut) *errOut = err;
        if (errCode) {
            if (osErr == -1743 /* errAEEventNotPermitted */) {
                *errCode = 5;
            } else if (osErr == procNotFound || osErr == errAETimeout || isMissingTabAEError(osErr) || osErr == errAEEventNotHandled ||
                       [err containsString:@"not running"] || [err containsString:@"Deadline"]) {
                *errCode = 2;
            } else {
                *errCode = 3;
            }
        }
        return nil;
    }
    return res;
}

static NSString *aeRunJSOnTabSync(int winIdx, int tabIdx, NSString *js, BOOL activate, double timeoutSec, NSString **errOut, int *errCode) {
    return aeRunJSOnTabSyncEx(winIdx, tabIdx, js, activate, timeoutSec, errOut, errCode, NULL);
}

// Speculative 1-AE eval for arbitrary user JS on any target (active / W:T / needle)
// H2 + M3: Uses unique per-call random sentinel; ONLY retries on explicit tab miss or missing-tab AE (-1728/-1719 before JS runs).
// H3: Verifies tab identity on BOTH cached and cold paths in the same JS execution.
// M7: Preserves top-level 'use strict' directive prologue.
static NSString *wrapVerifiedRawJS(NSString *verifyExpr, NSString *missTok, NSString *userJs) {
    if (!verifyExpr || verifyExpr.length == 0) return userJs;
    NSString *strictLead = startsWithStrictDirective(userJs) ? @"'use strict';\n" : @"";
    return [NSString stringWithFormat:@"%@if(!(%@)){%@;}else{\n%@\n}", strictLead, verifyExpr, jsonStringLiteral(missTok), userJs];
}

static NSString *evalRawTarget(NSString *target, NSString *userJs, BOOL activate, double timeoutSec, int *outWin, int *outTab, NSString **errOut, int *errCode) {
    if (!target || target.length == 0) {
        if (errOut) *errOut = @"Empty tab target is not allowed.";
        if (errCode) *errCode = 1;
        return nil;
    }
    TabTarget tt;
    if (parseFixedTarget(target, &tt)) {
        if (outWin) *outWin = tt.win;
        if (outTab) *outTab = tt.tab;
        return aeRunJSOnTabSync(tt.win, tt.tab, userJs, activate, timeoutSec, errOut, errCode);
    }
    if (isInvalidFixedTarget(&tt)) {
        if (errOut) *errOut = invalidFixedTargetError(target);
        if (errCode) *errCode = 1;
        return nil;
    }

    double absDeadline = nowMono() + (timeoutSec > 0 ? timeoutSec : 15.0);
    NSString *needle = target.lowercaseString;
    NSDictionary *cached = lookupSpeculativeTab(needle);

    if (cached && !activate) {
        int cw = [cached[@"win"] intValue];
        int ct = [cached[@"tab"] intValue];
        NSString *mType = cached[@"matchType"] ?: @"url";
        NSString *cUrl = cached[@"url"] ?: @"";
        NSString *missTok = uniqueSentinel(@"TAB_MISS");
        NSString *verifyExpr = buildTabVerifyExpr(needle, mType, cUrl, YES);
        NSString *specJs = wrapVerifiedRawJS(verifyExpr, missTok, userJs);
        double remSpec = absDeadline - nowMono();
        if (remSpec <= 0) { if (errOut) *errOut = @"Deadline exceeded before eval."; if (errCode) *errCode = 2; return nil; }
        NSString *specErr = nil;
        int specCode = 0;
        OSStatus specOsErr = noErr;
        NSString *res = aeRunJSOnTabSyncEx(cw, ct, specJs, NO, remSpec, &specErr, &specCode, &specOsErr);
        if (!res) {
            if (isMissingTabAEError(specOsErr)) {
                // Tab index shifted/closed before any JS ran: safe to treat as cache miss and re-resolve!
                atomic_fetch_add(&gTabCacheMisses, 1);
                invalidateTabCache();
            } else {
                [gStateLock lock];
                [gTabCache removeObjectForKey:needle];
                [gStateLock unlock];
                if (errOut) *errOut = specErr;
                if (errCode) *errCode = specCode;
                return nil;
            }
        } else if (![res isEqualToString:missTok]) {
            atomic_fetch_add(&gTabCacheHits, 1);
            [gStateLock lock];
            putTabCacheEntry(needle, cached);
            [gStateLock unlock];
            if (outWin) *outWin = cw;
            if (outTab) *outTab = ct;
            return res;
        } else {
            atomic_fetch_add(&gTabCacheMisses, 1);
            invalidateTabCache();
        }
    } else if (!cached) {
        atomic_fetch_add(&gTabCacheMisses, 1);
    }

    if (absDeadline - nowMono() <= 0) {
        if (errOut) *errOut = @"Deadline exceeded before tab resolution.";
        if (errCode) *errCode = 2;
        return nil;
    }
    int w = 0, t = 0;
    NSString *coldUrl = nil, *coldType = nil;
    if (!resolveNeedleSyncDeadline(target, absDeadline, &w, &t, &coldUrl, nil, &coldType, errOut)) {
        if (errCode) *errCode = 2;
        return nil;
    }
    if (outWin) *outWin = w;
    if (outTab) *outTab = t;
    double remCold = absDeadline - nowMono();
    if (remCold <= 0) { if (errOut) *errOut = @"Deadline exceeded before eval."; if (errCode) *errCode = 2; return nil; }
    NSString *coldMiss = uniqueSentinel(@"TAB_MISS");
    NSString *coldVerify = buildTabVerifyExpr(needle, coldType ?: @"url", coldUrl, YES);
    NSString *coldJs = wrapVerifiedRawJS(coldVerify, coldMiss, userJs);
    NSString *res = aeRunJSOnTabSync(w, t, coldJs, activate, remCold, errOut, errCode);
    if (!res) return nil;
    if ([res isEqualToString:coldMiss]) {
        invalidateTabCache();
        if (errOut) *errOut = @"Tab changed between resolution and execution.";
        if (errCode) *errCode = 2;
        return nil;
    }
    return res;
}

// Speculative 1-AE runtime call (window.__sctl.<callExpr>) with 1-AE cold boot, content-hashed hot-upgrade (M9), and unique sentinels (M3).
static NSString *evalRuntimeTargetEx(NSString *target, NSString *callExpr, BOOL activate, BOOL isMutating, double timeoutSec, int *outWin, int *outTab, NSString **outResolvedUrl, NSString **outMatchType, NSString **errOut, int *errCode) {
    if (outResolvedUrl) *outResolvedUrl = nil;
    if (outMatchType) *outMatchType = nil;
    if (!target || target.length == 0) {
        if (errOut) *errOut = @"Empty tab target is not allowed.";
        if (errCode) *errCode = 1;
        return nil;
    }
    double absDeadline = nowMono() + (timeoutSec > 0 ? timeoutSec : 15.0);
    TabTarget tt;
    BOOL isFixed = parseFixedTarget(target, &tt);
    if (!isFixed && isInvalidFixedTarget(&tt)) {
        if (errOut) *errOut = invalidFixedTargetError(target);
        if (errCode) *errCode = 1;
        return nil;
    }
    int w = tt.win, t = tt.tab;
    NSString *needle = isFixed ? nil : target.lowercaseString;
    NSString *matchType = @"url";
    NSString *expectedUrl = nil;
    NSString *ready = runtimeReadyExpr();

    if (!isFixed) {
        NSDictionary *cached = lookupSpeculativeTab(needle);

        if (cached && !activate) {
            int cw = [cached[@"win"] intValue];
            int ct = [cached[@"tab"] intValue];
            NSString *cType = cached[@"matchType"] ?: @"url";
            NSString *cUrl = cached[@"url"] ?: @"";
            NSString *missTok = uniqueSentinel(@"TAB_MISS");
            NSString *initTok = uniqueSentinel(@"NEED_INIT");
            NSString *verifyExpr = buildTabVerifyExpr(needle, cType, cUrl, isMutating);
            BOOL likelyLoaded = isRuntimeLikelyLoaded(cw, ct, cUrl);
            NSString *fastJs = likelyLoaded
                ? [NSString stringWithFormat:@"!(%@)?%@:((%@)?(%@):%@)",
                    verifyExpr, jsonStringLiteral(missTok), ready, callExpr, jsonStringLiteral(initTok)]
                : [NSString stringWithFormat:@"if(!(%@)){%@;}else{if(!(%@)){%@;}\n%@}",
                    verifyExpr, jsonStringLiteral(missTok), ready, runtimeBootPrefix(), callExpr];
            double remFast = absDeadline - nowMono();
            if (remFast <= 0) { if (errOut) *errOut = @"Deadline exceeded before runtime call."; if (errCode) *errCode = 2; return nil; }
            NSString *sErr = nil; int sCode = 0; OSStatus sOsErr = noErr;
            NSString *res = aeRunJSOnTabSyncEx(cw, ct, fastJs, NO, remFast, &sErr, &sCode, &sOsErr);
            if (!res) {
                if (isMissingTabAEError(sOsErr)) {
                    atomic_fetch_add(&gTabCacheMisses, 1);
                    invalidateTabCache();
                } else {
                    [gStateLock lock];
                    [gTabCache removeObjectForKey:needle];
                    [gStateLock unlock];
                    if (errOut) *errOut = sErr;
                    if (errCode) *errCode = sCode;
                    return nil;
                }
            } else if (![res isEqualToString:missTok]) {
                atomic_fetch_add(&gTabCacheHits, 1);
                [gStateLock lock];
                putTabCacheEntry(needle, cached);
                [gStateLock unlock];
                if (outWin) *outWin = cw;
                if (outTab) *outTab = ct;
                if (outResolvedUrl) *outResolvedUrl = cUrl;
                if (outMatchType) *outMatchType = cType;
                if (likelyLoaded && [res isEqualToString:initTok]) {
                    double remBoot = absDeadline - nowMono();
                    if (remBoot <= 0) { if (errOut) *errOut = @"Deadline exceeded before runtime injection."; if (errCode) *errCode = 2; return nil; }
                    atomic_fetch_add(&gRuntimeInits, 1);
                    NSString *bootMiss = uniqueSentinel(@"TAB_MISS");
                    NSString *bootVerify = buildTabVerifyExpr(needle, cType, cUrl, isMutating);
                    NSString *bootJs = [NSString stringWithFormat:@"if(!(%@)){%@;}else{%@;\n%@}",
                        bootVerify, jsonStringLiteral(bootMiss), runtimeBootPrefix(), callExpr];
                    NSString *bRes = aeRunJSOnTabSync(cw, ct, bootJs, NO, remBoot, errOut, errCode);
                    if (!bRes) return nil;
                    if ([bRes isEqualToString:bootMiss]) {
                        invalidateTabCache();
                        if (errOut) *errOut = @"Tab changed before runtime injection completed.";
                        if (errCode) *errCode = 2;
                        return nil;
                    }
                    markRuntimeLoaded(cw, ct, cUrl);
                    return bRes;
                }
                if (!likelyLoaded) {
                    atomic_fetch_add(&gRuntimeInits, 1);
                    markRuntimeLoaded(cw, ct, cUrl);
                } else {
                    atomic_fetch_add(&gRuntimeHits, 1);
                }
                return res;
            } else {
                atomic_fetch_add(&gTabCacheMisses, 1);
                invalidateTabCache();
            }
        } else if (!cached) {
            atomic_fetch_add(&gTabCacheMisses, 1);
        }

        if (absDeadline - nowMono() <= 0) {
            if (errOut) *errOut = @"Deadline exceeded before tab resolution.";
            if (errCode) *errCode = 2;
            return nil;
        }
        if (!resolveNeedleSyncDeadline(target, absDeadline, &w, &t, &expectedUrl, nil, &matchType, errOut)) {
            if (errCode) *errCode = 2;
            return nil;
        }
    }

    if (outWin) *outWin = w;
    if (outTab) *outTab = t;
    if (outResolvedUrl) *outResolvedUrl = expectedUrl;
    if (outMatchType) *outMatchType = matchType;

    NSString *missTok = uniqueSentinel(@"TAB_MISS");
    NSString *initTok = uniqueSentinel(@"NEED_INIT");
    NSString *coldGuard = (!isFixed && isMutating) ? buildTabVerifyExpr(needle, matchType, expectedUrl, YES) : nil;
    BOOL likelyLoaded = isRuntimeLikelyLoaded(w, t, expectedUrl ?: @"");
    NSString *fastJs;
    if (likelyLoaded) {
        fastJs = coldGuard
            ? [NSString stringWithFormat:@"!(%@)?%@:((%@)?(%@):%@)",
                coldGuard, jsonStringLiteral(missTok), ready, callExpr, jsonStringLiteral(initTok)]
            : [NSString stringWithFormat:@"(%@)?(%@):%@", ready, callExpr, jsonStringLiteral(initTok)];
    } else {
        fastJs = coldGuard
            ? [NSString stringWithFormat:@"if(!(%@)){%@;}else{if(!(%@)){%@;}\n%@}",
                coldGuard, jsonStringLiteral(missTok), ready, runtimeBootPrefix(), callExpr]
            : [NSString stringWithFormat:@"if(!(%@)){%@;}\n%@", ready, runtimeBootPrefix(), callExpr];
    }
    double rem1 = absDeadline - nowMono();
    if (rem1 <= 0) { if (errOut) *errOut = @"Deadline exceeded before runtime call."; if (errCode) *errCode = 2; return nil; }
    NSString *res = aeRunJSOnTabSync(w, t, fastJs, activate, rem1, errOut, errCode);
    if (!res) return nil;
    if (coldGuard && [res isEqualToString:missTok]) {
        invalidateTabCache();
        if (errOut) *errOut = @"Tab changed between resolution and execution.";
        if (errCode) *errCode = 2;
        return nil;
    }
    if (likelyLoaded && [res isEqualToString:initTok]) {
        double rem2 = absDeadline - nowMono();
        if (rem2 <= 0) { if (errOut) *errOut = @"Deadline exceeded before runtime injection."; if (errCode) *errCode = 2; return nil; }
        atomic_fetch_add(&gRuntimeInits, 1);
        NSString *bootMiss = uniqueSentinel(@"TAB_MISS");
        NSString *bootJs = coldGuard
            ? [NSString stringWithFormat:@"if(!(%@)){%@;}else{%@;\n%@}", coldGuard, jsonStringLiteral(bootMiss), runtimeBootPrefix(), callExpr]
            : [NSString stringWithFormat:@"%@;\n%@", runtimeBootPrefix(), callExpr];
        NSString *bRes = aeRunJSOnTabSync(w, t, bootJs, NO, rem2, errOut, errCode);
        if (!bRes) return nil;
        if (coldGuard && [bRes isEqualToString:bootMiss]) {
            invalidateTabCache();
            if (errOut) *errOut = @"Tab changed before runtime injection completed.";
            if (errCode) *errCode = 2;
            return nil;
        }
        markRuntimeLoaded(w, t, expectedUrl ?: @"");
        return bRes;
    }
    if (!likelyLoaded) {
        atomic_fetch_add(&gRuntimeInits, 1);
        markRuntimeLoaded(w, t, expectedUrl ?: @"");
    } else {
        atomic_fetch_add(&gRuntimeHits, 1);
    }
    return res;
}

static NSString *evalRuntimeTarget(NSString *target, NSString *callExpr, BOOL activate, BOOL isMutating, double timeoutSec, int *outWin, int *outTab, NSString **errOut, int *errCode) {
    return evalRuntimeTargetEx(target, callExpr, activate, isMutating, timeoutSec, outWin, outTab, NULL, NULL, errOut, errCode);
}

static NSString *evalRuntimeOnVerifiedTabEx(int w, int t, NSString *verifyExpr, NSString *callExpr, BOOL activate, double timeoutSec, NSString **errOut, int *errCode, BOOL *outTabShifted) {
    if (outTabShifted) *outTabShifted = NO;
    double absDeadline = nowMono() + (timeoutSec > 0 ? timeoutSec : 15.0);
    NSString *ready = runtimeReadyExpr();
    NSString *missTok = uniqueSentinel(@"TAB_MISS");
    NSString *initTok = uniqueSentinel(@"NEED_INIT");
    BOOL likelyLoaded = isRuntimeLikelyLoaded(w, t, @"");
    NSString *fastJs;
    if (likelyLoaded) {
        fastJs = (verifyExpr.length > 0)
            ? [NSString stringWithFormat:@"!(%@)?%@:((%@)?(%@):%@)",
                verifyExpr, jsonStringLiteral(missTok), ready, callExpr, jsonStringLiteral(initTok)]
            : [NSString stringWithFormat:@"(%@)?(%@):%@", ready, callExpr, jsonStringLiteral(initTok)];
    } else {
        fastJs = (verifyExpr.length > 0)
            ? [NSString stringWithFormat:@"if(!(%@)){%@;}else{if(!(%@)){%@;}\n%@}",
                verifyExpr, jsonStringLiteral(missTok), ready, runtimeBootPrefix(), callExpr]
            : [NSString stringWithFormat:@"if(!(%@)){%@;}\n%@", ready, runtimeBootPrefix(), callExpr];
    }
    double rem1 = absDeadline - nowMono();
    if (rem1 <= 0) { if (errOut) *errOut = @"Deadline exceeded before runtime call."; if (errCode) *errCode = 2; return nil; }
    NSString *res = aeRunJSOnTabSync(w, t, fastJs, activate, rem1, errOut, errCode);
    if (!res) return nil;
    if (verifyExpr.length > 0 && [res isEqualToString:missTok]) {
        invalidateTabCache();
        if (outTabShifted) *outTabShifted = YES;
        if (errOut) *errOut = @"Tab identity changed during multi-step command.";
        if (errCode) *errCode = 2;
        return nil;
    }
    if (likelyLoaded && [res isEqualToString:initTok]) {
        double rem2 = absDeadline - nowMono();
        if (rem2 <= 0) { if (errOut) *errOut = @"Deadline exceeded before runtime injection."; if (errCode) *errCode = 2; return nil; }
        atomic_fetch_add(&gRuntimeInits, 1);
        NSString *bootMiss = uniqueSentinel(@"TAB_MISS");
        NSString *bootJs = (verifyExpr.length > 0)
            ? [NSString stringWithFormat:@"if(!(%@)){%@;}else{%@;\n%@}", verifyExpr, jsonStringLiteral(bootMiss), runtimeBootPrefix(), callExpr]
            : [NSString stringWithFormat:@"%@;\n%@", runtimeBootPrefix(), callExpr];
        NSString *bRes = aeRunJSOnTabSync(w, t, bootJs, NO, rem2, errOut, errCode);
        if (!bRes) return nil;
        if (verifyExpr.length > 0 && [bRes isEqualToString:bootMiss]) {
            invalidateTabCache();
            if (outTabShifted) *outTabShifted = YES;
            if (errOut) *errOut = @"Tab identity changed before runtime injection completed.";
            if (errCode) *errCode = 2;
            return nil;
        }
        markRuntimeLoaded(w, t, @"");
        return bRes;
    }
    if (!likelyLoaded) {
        atomic_fetch_add(&gRuntimeInits, 1);
        markRuntimeLoaded(w, t, @"");
    } else {
        atomic_fetch_add(&gRuntimeHits, 1);
    }
    return res;
}

static NSString *evalRuntimeOnVerifiedTab(int w, int t, NSString *verifyExpr, NSString *callExpr, BOOL activate, double timeoutSec, NSString **errOut, int *errCode) {
    return evalRuntimeOnVerifiedTabEx(w, t, verifyExpr, callExpr, activate, timeoutSec, errOut, errCode, NULL);
}

static NSString *evalRuntimeOnConcreteTab(int w, int t, NSString *callExpr, BOOL activate, double timeoutSec, NSString **errOut, int *errCode) {
    return evalRuntimeOnVerifiedTab(w, t, nil, callExpr, activate, timeoutSec, errOut, errCode);
}

// MARK: - File / Payload Helpers

static NSString *resolveFilePath(NSString *path, NSString *cwd) {
    if (!path || path.length == 0) return @"";
    if ([path hasPrefix:@"~"]) return [path stringByExpandingTildeInPath];
    if ([path hasPrefix:@"/"]) return path;
    if (cwd.length > 0) return [cwd stringByAppendingPathComponent:path];
    return path;
}

static NSString *readFileText(NSString *path, NSString *cwd, NSString **errOut) {
    NSString *exp = resolveFilePath(path, cwd);
    NSError *err = nil;
    NSString *txt = [NSString stringWithContentsOfFile:exp encoding:NSUTF8StringEncoding error:&err];
    if (!txt) {
        if (errOut) *errOut = [NSString stringWithFormat:@"Cannot read file: %@", exp];
        return nil;
    }
    return txt;
}

static NSString *guessMime(NSString *name) {
    NSString *ext = name.pathExtension.lowercaseString;
    static NSDictionary *map = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        map = @{
            @"pdf": @"application/pdf", @"csv": @"text/csv", @"xml": @"application/xml",
            @"json": @"application/json", @"txt": @"text/plain", @"png": @"image/png",
            @"jpg": @"image/jpeg", @"jpeg": @"image/jpeg", @"webp": @"image/webp",
            @"zip": @"application/zip", @"html": @"text/html", @"sie": @"text/plain", @"se": @"text/plain"
        };
    });
    return map[ext] ?: @"application/octet-stream";
}

static NSDictionary *readFileBase64(NSString *path, NSString *cwd, NSString **errOut) {
    NSString *exp = resolveFilePath(path, cwd);
    NSData *d = [NSData dataWithContentsOfFile:exp];
    if (!d) {
        if (errOut) *errOut = [NSString stringWithFormat:@"Cannot read binary file: %@", exp];
        return nil;
    }
    NSString *name = exp.lastPathComponent;
    return @{
        @"name": name,
        @"mime": guessMime(name),
        @"size": @(d.length),
        @"b64": [d base64EncodedStringWithOptions:0],
    };
}

static NSString *resolvePayload(NSString *spec, NSString *cwd, NSString *stdinData, NSString **errOut) {
    if ([spec isEqualToString:@"-"]) return stdinData ?: @"";
    if ([spec hasPrefix:@"@"]) return readFileText([spec substringFromIndex:1], cwd, errOut);
    return spec ?: @"";
}

// MARK: - Cooperative Polling Helpers (sleep OFF gAEQueue, strict monotonic deadline M1, verified tab H3)

static NSString *buildWaitWrappedJS(NSString *curVerify, NSString *curExpectedUrl, BOOL tabIsIntentionallyBlank, NSString *missTok, NSString *pendingTok, NSString *inner) {
    if (curVerify.length > 0) {
        if (!isBlankBrowserUrl(curExpectedUrl)) {
            return [NSString stringWithFormat:@"!(%@)?((location.href===\"about:blank\"||location.href===\"\")?%@:%@):(%@)",
                curVerify, jsonStringLiteral(pendingTok), jsonStringLiteral(missTok), inner];
        }
        return [NSString stringWithFormat:@"!(%@)?%@:(%@)", curVerify, jsonStringLiteral(missTok), inner];
    }
    if (!tabIsIntentionallyBlank) {
        return [NSString stringWithFormat:@"((location.href===\"about:blank\"||location.href===\"\")?%@:(%@))",
            jsonStringLiteral(pendingTok), inner];
    }
    return inner;
}

typedef NSString *(^WaitRunJSBlock)(NSString *js, double timeoutSec, NSString *missTok, NSString *pendingTok, NSString *curVerify);
typedef NSString *(^WaitReadPUrlBlock)(double timeoutSec);

static NSDictionary *waitExprCore(
    NSString *verifyExpr,
    NSString *expectedUrl,
    NSString *needleLower,
    NSString *matchType,
    NSString *expr,
    double absDeadline,
    double explicitIntervalSec,
    WaitRunJSBlock runJS,
    WaitReadPUrlBlock readPUrl,
    NSString **outUpdatedVerifyExpr,
    NSString **outUpdatedUrl
) {
    double start = nowMono();
    NSString *curVerify = verifyExpr;
    NSString *curExpectedUrl = expectedUrl;
    NSString *curMatchType = matchType ?: @"url";
    BOOL sawPendingNav = NO;
    BOOL tabIsIntentionallyBlank = NO;
    NSString *missTok = uniqueSentinel(@"TAB_MISS");
    NSString *pendingTok = uniqueSentinel(@"NAV_PENDING");
    NSString *inner = [NSString stringWithFormat:@"(() => { const v = (%@); return JSON.stringify({ truthy: Boolean(v), value: v === undefined ? null : v }); })()", expr];
    NSString *wrapped = buildWaitWrappedJS(curVerify, curExpectedUrl, tabIsIntentionallyBlank, missTok, pendingTok, inner);
    int attempt = 0;
    while (1) {
        double rem = absDeadline - nowMono();
        if (rem <= 0) {
            return @{
                @"ok": @NO,
                @"timeout": @YES,
                @"elapsedMs": @((long)((nowMono() - start) * 1000.0)),
                @"expr": expr,
                @"polls": @(attempt),
            };
        }
        NSString *raw = runJS(wrapped, MIN(10.0, rem), missTok, pendingTok, curVerify);
        if (raw) {
            if ([raw isEqualToString:pendingTok]) {
                double remP = absDeadline - nowMono();
                if (remP <= 0) {
                    return @{
                        @"ok": @NO,
                        @"timeout": @YES,
                        @"elapsedMs": @((long)((nowMono() - start) * 1000.0)),
                        @"expr": expr,
                        @"polls": @(attempt + 1),
                    };
                }
                NSString *curPUrl = readPUrl(MIN(5.0, remP)) ?: @"";
                if (curVerify.length > 0) {
                    if (!safariPendingNavMatches(curPUrl, curExpectedUrl, needleLower)) {
                        invalidateTabCache();
                        return @{
                            @"ok": @NO,
                            @"tabChanged": @YES,
                            @"error": @"Tab identity changed while waiting.",
                            @"elapsedMs": @((long)((nowMono() - start) * 1000.0)),
                            @"polls": @(attempt + 1),
                        };
                    }
                    sawPendingNav = YES;
                    if (curPUrl.length > 0 && ![curPUrl isEqualToString:curExpectedUrl]) {
                        curExpectedUrl = curPUrl;
                        curVerify = (needleLower.length > 0)
                            ? buildTabVerifyExpr(needleLower, curMatchType, curExpectedUrl, YES)
                            : buildUrlEqualsExpr(curExpectedUrl);
                        wrapped = buildWaitWrappedJS(curVerify, curExpectedUrl, tabIsIntentionallyBlank, missTok, pendingTok, inner);
                    }
                } else {
                    if (!isBlankBrowserUrl(curPUrl)) {
                        // Fixed target is mid-navigation from provisional about:blank to curPUrl; wait for commit!
                        sawPendingNav = YES;
                    } else {
                        // Tab genuinely IS blank (about:blank / Favorites); evaluate expr immediately without stalling.
                        tabIsIntentionallyBlank = YES;
                        wrapped = buildWaitWrappedJS(curVerify, curExpectedUrl, tabIsIntentionallyBlank, missTok, pendingTok, inner);
                        double remNow = absDeadline - nowMono();
                        if (remNow > 0) {
                            NSString *blankRaw = runJS(wrapped, MIN(10.0, remNow), missTok, pendingTok, curVerify);
                            if (blankRaw) {
                                NSDictionary *parsed = jsonParse(blankRaw);
                                if ([parsed isKindOfClass:[NSDictionary class]] && [parsed[@"truthy"] boolValue]) {
                                    if (outUpdatedVerifyExpr) *outUpdatedVerifyExpr = curVerify;
                                    if (outUpdatedUrl) *outUpdatedUrl = curExpectedUrl;
                                    return @{
                                        @"ok": @YES,
                                        @"value": parsed[@"value"] ?: [NSNull null],
                                        @"elapsedMs": @((long)((nowMono() - start) * 1000.0)),
                                        @"polls": @(attempt + 1),
                                    };
                                }
                            }
                        }
                    }
                }
            } else if (curVerify.length > 0 && [raw isEqualToString:missTok]) {
                BOOL rebound = NO;
                if (sawPendingNav && needleLower.length > 0 && [curMatchType isEqualToString:@"url"]) {
                    double remR = absDeadline - nowMono();
                    if (remR > 0) {
                        NSString *curPUrl = readPUrl(MIN(5.0, remR)) ?: @"";
                        if (!isBlankBrowserUrl(curPUrl) &&
                            [curPUrl.lowercaseString containsString:needleLower] &&
                            ![curPUrl isEqualToString:curExpectedUrl]) {
                            curExpectedUrl = curPUrl;
                            curVerify = buildTabVerifyExpr(needleLower, curMatchType, curExpectedUrl, YES);
                            wrapped = buildWaitWrappedJS(curVerify, curExpectedUrl, tabIsIntentionallyBlank, missTok, pendingTok, inner);
                            sawPendingNav = NO;
                            rebound = YES;
                        }
                    }
                }
                if (rebound) {
                    attempt++;
                    continue;
                }
                invalidateTabCache();
                return @{
                    @"ok": @NO,
                    @"tabChanged": @YES,
                    @"error": @"Tab identity changed while waiting.",
                    @"elapsedMs": @((long)((nowMono() - start) * 1000.0)),
                    @"polls": @(attempt + 1),
                };
            } else {
                NSDictionary *parsed = jsonParse(raw);
                if ([parsed isKindOfClass:[NSDictionary class]] && [parsed[@"truthy"] boolValue]) {
                    if (outUpdatedVerifyExpr) *outUpdatedVerifyExpr = curVerify;
                    if (outUpdatedUrl) *outUpdatedUrl = curExpectedUrl;
                    return @{
                        @"ok": @YES,
                        @"value": parsed[@"value"] ?: [NSNull null],
                        @"elapsedMs": @((long)((nowMono() - start) * 1000.0)),
                        @"polls": @(attempt + 1),
                    };
                }
            }
        }
        double remAfter = absDeadline - nowMono();
        if (remAfter <= 0) {
            return @{
                @"ok": @NO,
                @"timeout": @YES,
                @"elapsedMs": @((long)((nowMono() - start) * 1000.0)),
                @"expr": expr,
                @"polls": @(attempt + 1),
            };
        }
        double sleepSec = explicitIntervalSec > 0
            ? explicitIntervalSec
            : MIN(0.2, 0.025 * pow(2.0, MIN(attempt, 3)));
        sleepSec = MIN(sleepSec, remAfter);
        attempt++;
        if (sleepSec > 0) usleep((useconds_t)(sleepSec * 1e6));
    }
}

static NSDictionary *waitExprOnTabDeadlineEx(
    int w, int t,
    NSString *verifyExpr,
    NSString *expectedUrl,
    NSString *needleLower,
    NSString *matchType,
    NSString *expr,
    double absDeadline,
    double explicitIntervalSec,
    NSString **outUpdatedVerifyExpr,
    NSString **outUpdatedUrl
) {
    return waitExprCore(
        verifyExpr, expectedUrl, needleLower, matchType, expr, absDeadline, explicitIntervalSec,
        ^NSString *(NSString *js, double timeoutSec, NSString *missTok, NSString *pendingTok, NSString *curVerify) {
            (void)missTok; (void)pendingTok; (void)curVerify;
            NSString *err = nil; int code = 0;
            return aeRunJSOnTabSync(w, t, js, NO, timeoutSec, &err, &code);
        },
        ^NSString *(double timeoutSec) {
            __block NSString *u = @"";
            dispatch_sync(gAEQueue, ^{
                double qRem = absDeadline - nowMono();
                if (qRem > 0) u = aeGetTabPropLockedWithTimeout(w, t, 'pURL', MIN(timeoutSec, qRem));
            });
            return u ?: @"";
        },
        outUpdatedVerifyExpr,
        outUpdatedUrl
    );
}

static NSInteger parallelReadMaxChars(NSDictionary *t) {
    id rawMax = t[@"max"] ?: t[@"maxText"];
    return isStrictJsonNumber(rawMax) ? [(NSNumber *)rawMax integerValue] : 12000;
}

// C9 + G3: Pure classifier for sibling-tab docId probe replies (unit-tested in _test-wait-nav).
// The original tab ran JS (it had window.__sctlDocId), so Safari's errAEEventNotHandled (-1708) on non-scriptable
// tabs (Start Page / PDF) is a verified no-match; all transport errors, timeouts (-1712), missing/illegal tabs
// (-1728/-1719), other AE errors, empty/missing direct objects, or matching docIds fail closed (return YES).
static BOOL classifyDocIdProbeReply(OSStatus sendErr, BOOL hasReplyErr, SInt32 replyErr, NSString *replyText, NSString *expectedDocId, NSString *noneTok) {
    if (sendErr != noErr) return YES;
    if (hasReplyErr && replyErr != 0) {
        if (replyErr == errAEEventNotHandled) return NO;
        return YES;
    }
    if (replyText.length == 0) return YES;
    if ([replyText isEqualToString:noneTok]) return NO;
    if ([replyText isEqualToString:expectedDocId]) return YES;
    return NO;
}

// G8 + C30 + N-R5-2 + G3 + C9: Pipeline-check whether `docId` still lives on another tab index in window `w`
// (detects tab reorder or earlier-tab insertion). Uses classifyDocIdProbeReply to fail closed on uncertain/error replies
// while treating Safari's non-scriptable Start Page/PDF (-1708) as a verified no-match.
static BOOL aeDocIdExistsInOtherTab(int w, int skipTab, int tabCount, NSString *docId, double timeoutSec) {
    if (w <= 0 || tabCount <= 0 || docId.length == 0) return YES;
    if (tabCount == 1) return NO;
    if (timeoutSec <= 0) return YES;
    NSMutableArray<NSNumber *> *others = [NSMutableArray arrayWithCapacity:(NSUInteger)tabCount];
    for (int k = 1; k <= tabCount; k++) {
        if (k != skipTab) [others addObject:@(k)];
    }
    if (others.count == 0) return NO;
    __block BOOL foundOrUncertain = NO;
    NSString *noneTok = uniqueSentinel(@"NODOC");
    NSString *probeJs = [NSString stringWithFormat:@"(typeof window.__sctlDocId==='string'&&window.__sctlDocId?window.__sctlDocId:%@)", jsonStringLiteral(noneTok)];
    aePipeline(others.count, MIN(5.0, timeoutSec), ^OSStatus(NSUInteger idx, pid_t pid, AppleEvent *evt) {
        return buildTabJSEvent(pid, w, others[idx].intValue, probeJs, evt);
    }, ^(NSUInteger idx, const AppleEvent *reply, OSStatus err) {
        (void)idx;
        SInt32 replyErr = 0;
        BOOL hasReplyErr = (err == noErr && AEGetParamPtr(reply, keyErrorNumber, typeSInt32, NULL, &replyErr, sizeof(replyErr), NULL) == noErr);
        NSString *txt = (err == noErr && (!hasReplyErr || replyErr == 0)) ? parseTextReply(reply) : @"";
        if (classifyDocIdProbeReply(err, hasReplyErr, replyErr, txt, docId, noneTok)) {
            foundOrUncertain = YES;
        }
    });
    return foundOrUncertain;
}

// M1 + M3 + M4 + H3: First select attempt uses callDeadline (so waitMs:0 still runs once!),
static NSString *settleArmJS(void);
static NSString *settleEnsureArmJS(void);

// async pickOption retries use pollDeadline and pass per-invocation comboToken, ONLY retrying on pending:true.
// armSettleMode: 0 = none, 1 = fresh settleArmJS, 2 = reuse active settle tracking (settleEnsureArmJS).
// outInitialTabShifted (C24/G31/N-R4-1) is set ONLY when the first verified call misses BEFORE window.__sctl.select mutates DOM.
static NSDictionary *runSelectOnTabEx(int w, int t, NSString *verifyExpr, NSString *control, BOOL isCss, NSString *val, BOOL activate, BOOL allowSubmit, int armSettleMode, double callDeadline, double pollDeadline, NSString **errOut, int *errCode, BOOL *outInitialTabShifted) {
    if (outInitialTabShifted) *outInitialTabShifted = NO;
    double rem0 = callDeadline - nowMono();
    if (rem0 <= 0) {
        if (errOut) *errOut = @"Deadline exceeded before select";
        if (errCode) *errCode = 2;
        return nil;
    }
    NSString *baseCall = [NSString stringWithFormat:@"window.__sctl.select(%@, %@, %@, %@)",
        jsonStringLiteral(control), isCss ? @"true" : @"false", jsonStringLiteral(val), allowSubmit ? @"true" : @"false"];
    NSString *call = (armSettleMode > 0)
        ? [NSString stringWithFormat:@"(()=>{%@return %@;})()", armSettleMode == 2 ? settleEnsureArmJS() : settleArmJS(), baseCall]
        : baseCall;
    NSString *raw = evalRuntimeOnVerifiedTabEx(w, t, verifyExpr, call, activate, MIN(15.0, rem0), errOut, errCode, outInitialTabShifted);
    if (!raw) return nil;
    id parsedObj = jsonParse(raw);
    if (![parsedObj isKindOfClass:[NSDictionary class]]) {
        if (errOut) *errOut = @"Invalid JSON from select";
        if (errCode) *errCode = 3;
        return nil;
    }
    NSMutableDictionary *parsed = [parsedObj mutableCopy];
    if ([parsed[@"ok"] boolValue] || !isStrictJsonTrue(parsed[@"pending"])) {
        [parsed removeObjectForKey:@"pending"];
        [parsed removeObjectForKey:@"comboToken"];
        return parsed;
    }
    NSString *comboTok = [parsed[@"comboToken"] isKindOfClass:[NSString class]] ? parsed[@"comboToken"] : @"";
    // Async SPA combobox: poll OFF gAEQueue ONLY while pending === true (never retry after uncertain AE error!)
    // C7: Always reuse active settle tracking on pickOption polls so pending timers/fetches from the first call are preserved.
    NSString *basePoll = [NSString stringWithFormat:@"window.__sctl.pickOption(%@, %@, %@, %@)",
        jsonStringLiteral(control), jsonStringLiteral(val), allowSubmit ? @"true" : @"false", jsonStringLiteral(comboTok)];
    NSString *pollCall = (armSettleMode > 0) ? [NSString stringWithFormat:@"(()=>{%@return %@;})()", settleEnsureArmJS(), basePoll] : basePoll;
    double effPollDl = MIN(callDeadline, pollDeadline);
    int attempt = 0;
    while (1) {
        double rem = effPollDl - nowMono();
        if (rem <= 0) break;
        double sleepSec = MIN(rem, MIN(0.08, 0.02 * pow(2.0, MIN(attempt, 2))));
        if (sleepSec > 0) usleep((useconds_t)(sleepSec * 1e6));
        double remCall = effPollDl - nowMono();
        if (remCall <= 0) break;
        attempt++;
        NSString *pErr = nil; int pCode = 0;
        NSString *r2 = evalRuntimeOnVerifiedTab(w, t, verifyExpr, pollCall, NO, MIN(10.0, remCall), &pErr, &pCode);
        if (!r2) {
            if (errOut) *errOut = pErr ?: @"AppleEvent failed during select option poll";
            if (errCode) *errCode = pCode > 0 ? pCode : 3;
            return nil;
        }
        id p2Obj = jsonParse(r2);
        if (![p2Obj isKindOfClass:[NSDictionary class]]) {
            if (errOut) *errOut = @"Invalid JSON from pickOption poll";
            if (errCode) *errCode = 3;
            return nil;
        }
        parsed = [p2Obj mutableCopy];
        if ([parsed[@"ok"] boolValue] || [parsed[@"blocked"] boolValue] || !isStrictJsonTrue(parsed[@"pending"])) {
            parsed[@"waitedPolls"] = @(attempt);
            [parsed removeObjectForKey:@"pending"];
            [parsed removeObjectForKey:@"comboToken"];
            return parsed;
        }
    }
    [parsed removeObjectForKey:@"pending"];
    [parsed removeObjectForKey:@"comboToken"];
    return parsed;
}

// MARK: - Private Directory & Cross-Daemon OS Input Lock (H8, M16)

static int openVerifiedPrivateDir(NSString *dirPath) {
    uid_t uid = getuid();
    struct stat st;
    if (lstat(dirPath.UTF8String, &st) != 0) {
        if (mkdir(dirPath.UTF8String, 0700) != 0 && errno != EEXIST) return -1;
    }
    int dfd = open(dirPath.UTF8String, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    if (dfd < 0) return -1;
    struct stat fst;
    if (fstat(dfd, &fst) != 0 || !S_ISDIR(fst.st_mode) || fst.st_uid != uid) {
        close(dfd);
        return -1;
    }
    if ((fst.st_mode & 077) != 0) {
        if (fchmod(dfd, 0700) != 0) {
            close(dfd);
            return -1;
        }
    }
    return dfd;
}

static int acquireOsInputLock(NSString **errOut) {
    NSString *dir = [NSString stringWithFormat:@"/tmp/mac-use-input-%u", (unsigned)getuid()];
    int dfd = openVerifiedPrivateDir(dir);
    if (dfd < 0) {
        if (errOut) *errOut = [NSString stringWithFormat:@"Failed to verify private OS input lock dir: %@", dir];
        return -1;
    }
    int lfd = openat(dfd, "input.lock", O_CREAT | O_RDWR | O_NOFOLLOW, 0600);
    close(dfd);
    if (lfd < 0) {
        if (errOut) *errOut = @"Failed to open OS input lock file";
        return -1;
    }
    struct stat st;
    if (fstat(lfd, &st) != 0 || st.st_uid != getuid() || flock(lfd, LOCK_EX) != 0) {
        close(lfd);
        if (errOut) *errOut = @"Failed to acquire OS input lock";
        return -1;
    }
    [gStateLock lock];
    gActiveOsTx++;
    [gStateLock unlock];
    return lfd;
}

static void releaseOsInputLock(int lfd) {
    if (lfd >= 0) {
        [gStateLock lock];
        if (gActiveOsTx > 0) gActiveOsTx--;
        [gStateLock unlock];
        (void)flock(lfd, LOCK_UN);
        close(lfd);
    }
}

// MARK: - Window Bounds, AXWebArea Measurement, CGEvent OS Input & Screenshot Stitching

static pid_t currentSafariPidSync(void) {
    __block pid_t pid = 0;
    dispatch_sync(gAEQueue, ^{ pid = lookupSafariPidLocked(); });
    return pid;
}

static BOOL isAppFrontmostLiveAX(pid_t pid) {
    if (pid <= 0 || !AXIsProcessTrusted()) return NO;
    AXUIElementRef axApp = AXUIElementCreateApplication(pid);
    if (!axApp) return NO;
    AXUIElementSetMessagingTimeout(axApp, 0.3);
    CFTypeRef fmRef = NULL;
    AXError err = AXUIElementCopyAttributeValue(axApp, kAXFrontmostAttribute, &fmRef);
    CFRelease(axApp);
    if (err == kAXErrorSuccess && fmRef) {
        BOOL isFm = (CFGetTypeID(fmRef) == CFBooleanGetTypeID()) && CFBooleanGetValue((CFBooleanRef)fmRef);
        CFRelease(fmRef);
        return isFm;
    }
    return NO;
}

static pid_t frontmostAppPid(void) {
    // Query live focused application from WindowServer (NSWorkspace.frontmostApplication is cached on RunLoop).
    // Never call AXUIElementSetMessagingTimeout on the system-wide element: it sets the process-global AX timeout.
    if (AXIsProcessTrusted()) {
        AXUIElementRef sys = AXUIElementCreateSystemWide();
        if (sys) {
            CFTypeRef appRef = NULL;
            AXError err = AXUIElementCopyAttributeValue(sys, kAXFocusedApplicationAttribute, &appRef);
            CFRelease(sys);
            if (err == kAXErrorSuccess && appRef) {
                pid_t pid = 0;
                AXError pErr = AXUIElementGetPid((AXUIElementRef)appRef, &pid);
                CFRelease(appRef);
                if (pErr == kAXErrorSuccess && pid > 0) return pid;
            }
        }
    }
    NSRunningApplication *front = [[NSWorkspace sharedWorkspace] frontmostApplication];
    pid_t cand = front ? front.processIdentifier : 0;
    // Only trust NSWorkspace fallback if live AX confirms it (daemon has no RunLoop so cache can be stale).
    if (cand > 0 && AXIsProcessTrusted() && !isAppFrontmostLiveAX(cand)) return 0;
    return cand;
}

static BOOL restoreFrontmostApp(pid_t prevPid, pid_t safariPid) {
    if (prevPid <= 0 || prevPid == safariPid || kill(prevPid, 0) != 0) return NO;
    if (AXIsProcessTrusted()) {
        AXUIElementRef axPrev = AXUIElementCreateApplication(prevPid);
        if (axPrev) {
            AXUIElementSetMessagingTimeout(axPrev, 0.3);
            CFTypeRef winRef = NULL;
            if (AXUIElementCopyAttributeValue(axPrev, kAXFocusedWindowAttribute, &winRef) != kAXErrorSuccess || !winRef) {
                (void)AXUIElementCopyAttributeValue(axPrev, kAXMainWindowAttribute, &winRef);
            }
            if (winRef) {
                (void)AXUIElementPerformAction((AXUIElementRef)winRef, kAXRaiseAction);
                CFRelease(winRef);
            }
            (void)AXUIElementSetAttributeValue(axPrev, kAXFrontmostAttribute, kCFBooleanTrue);
            CFRelease(axPrev);
        }
    }
    NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:prevPid];
    if (app) {
        [app activateWithOptions:0];
    }
    for (int attempt = 0; attempt < 15; attempt++) {
        if (frontmostAppPid() == prevPid) return YES;
        usleep(10000);
    }
    return frontmostAppPid() == prevPid;
}

static BOOL isSafariFrontmost(pid_t safariPid) {
    if (safariPid <= 0) return NO;
    // Query live AXFrontmostAttribute directly from WindowServer: NSWorkspace.frontmostApplication
    // is cached on the main RunLoop and stays stale inside a background daemon without NSApplicationMain!
    if (AXIsProcessTrusted()) {
        return isAppFrontmostLiveAX(safariPid);
    }
    NSRunningApplication *front = [[NSWorkspace sharedWorkspace] frontmostApplication];
    return front && front.processIdentifier == safariPid;
}

static BOOL windowTitleMatchesExact(NSString *winTitle, NSString *expected) {
    if (winTitle.length == 0 || expected.length == 0) return NO;
    if ([winTitle isEqualToString:expected]) return YES;
    NSString *withSuffix = [expected stringByAppendingString:@" — Safari"];
    if ([winTitle isEqualToString:withSuffix]) return YES;
    NSString *withDash = [expected stringByAppendingString:@" - Safari"];
    if ([winTitle isEqualToString:withDash]) return YES;
    return NO;
}

// Pure window-selection helper (also unit-tested via _test-bg-screenshot-tx).
// Prefers exact kCGWindowNumber match against Safari's AppleEvent window id (immune to duplicate titles,
// minimized windows sharing a visible window's title, title decoration, and missing Screen Recording names).
// Falls back to exact title matching only when expectedWindowId == 0.
static NSDictionary *pickSafariWindowFromList(NSArray<NSDictionary *> *wins, int preferredIndex1Based, uint32_t expectedWindowId, NSString *titleHint, BOOL strictTitle, NSString **errOut) {
    if (wins.count == 0) {
        if (errOut) *errOut = @"No on-screen Safari window found (is Safari minimized or hidden?)";
        return nil;
    }
    if (expectedWindowId > 0) {
        for (NSDictionary *info in wins) {
            if ([info[(NSString *)kCGWindowNumber] unsignedIntValue] == expectedWindowId) {
                return info;
            }
        }
        if (errOut) *errOut = [NSString stringWithFormat:@"No on-screen Safari window found (window %d / id %u is minimized or on another Space).", preferredIndex1Based, expectedWindowId];
        return nil;
    }
    BOOL anyNamed = NO;
    for (NSDictionary *info in wins) {
        NSString *t = info[(NSString *)kCGWindowName] ?: @"";
        if (t.length > 0) { anyNamed = YES; break; }
    }
    if (titleHint.length > 0 && anyNamed) {
        NSMutableArray *exactMatches = [NSMutableArray array];
        for (NSDictionary *info in wins) {
            NSString *t = info[(NSString *)kCGWindowName] ?: @"";
            if (windowTitleMatchesExact(t, titleHint)) [exactMatches addObject:info];
        }
        if (exactMatches.count == 1) return exactMatches[0];
        if (exactMatches.count > 1) {
            if (strictTitle) {
                if (errOut) *errOut = [NSString stringWithFormat:@"Ambiguous Safari window title '%@' (%lu matching windows).", titleHint, (unsigned long)exactMatches.count];
                return nil;
            }
            return exactMatches[0];
        }
        if (errOut) *errOut = [NSString stringWithFormat:@"No on-screen Safari window matches '%@' (target window may be minimized or on another Space).", titleHint];
        return nil;
    }
    if (wins.count == 1) return wins[0];
    if (strictTitle) {
        if (errOut) *errOut = [NSString stringWithFormat:@"Could not uniquely identify Safari window for '%@' across %lu visible windows.", titleHint ?: @"", (unsigned long)wins.count];
        return nil;
    }
    NSInteger idx = preferredIndex1Based - 1;
    if (idx >= 0 && idx < (NSInteger)wins.count) return wins[idx];
    if (errOut) *errOut = [NSString stringWithFormat:@"Safari window index %d out of range (%lu visible windows).", preferredIndex1Based, (unsigned long)wins.count];
    return nil;
}

// H4: Unambiguous Safari window lookup via AE window id -> kCGWindowNumber (exact title fallback when id == 0).
static BOOL findSafariWindowInfo(pid_t safariPid, int preferredIndex1Based, uint32_t expectedWindowId, NSString *titleHint, BOOL strictTitle, uint32_t *outWid, CGRect *outBounds, NSString **errOut) {
    if (safariPid <= 0) safariPid = currentSafariPidSync();
    if (safariPid <= 0) {
        if (errOut) *errOut = @"Safari is not running.";
        return NO;
    }
    CFArrayRef arr = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID);
    if (!arr) {
        if (errOut) *errOut = @"Failed to query macOS window list.";
        return NO;
    }
    NSArray *list = CFBridgingRelease(arr);
    NSMutableArray *wins = [NSMutableArray array];
    for (NSDictionary *info in list) {
        if ([info[(NSString *)kCGWindowOwnerPID] intValue] != (int)safariPid) continue;
        if ([info[(NSString *)kCGWindowLayer] intValue] != 0) continue;
        NSDictionary *bounds = info[(NSString *)kCGWindowBounds];
        if ([bounds[@"Width"] doubleValue] < 100 || [bounds[@"Height"] doubleValue] < 100) continue;
        [wins addObject:info];
    }
    NSDictionary *picked = pickSafariWindowFromList(wins, preferredIndex1Based, expectedWindowId, titleHint, strictTitle, errOut);
    if (!picked) return NO;
    if (outWid) *outWid = [picked[(NSString *)kCGWindowNumber] unsignedIntValue];
    if (outBounds) {
        NSDictionary *b = picked[(NSString *)kCGWindowBounds];
        *outBounds = CGRectMake([b[@"X"] doubleValue], [b[@"Y"] doubleValue], [b[@"Width"] doubleValue], [b[@"Height"] doubleValue]);
    }
    return YES;
}

static BOOL axCopyPointSize(AXUIElementRef el, CGRect *outRect) {
    CFTypeRef posRef = NULL, szRef = NULL;
    if (AXUIElementCopyAttributeValue(el, kAXPositionAttribute, &posRef) != kAXErrorSuccess || !posRef) return NO;
    if (AXUIElementCopyAttributeValue(el, kAXSizeAttribute, &szRef) != kAXErrorSuccess || !szRef) {
        CFRelease(posRef);
        return NO;
    }
    CGPoint pt = CGPointZero;
    CGSize sz = CGSizeZero;
    BOOL ok = AXValueGetValue((AXValueRef)posRef, kAXValueCGPointType, &pt) &&
              AXValueGetValue((AXValueRef)szRef, kAXValueCGSizeType, &sz);
    CFRelease(posRef);
    CFRelease(szRef);
    if (ok && sz.width >= 50 && sz.height >= 50) {
        *outRect = CGRectMake(pt.x, pt.y, sz.width, sz.height);
        return YES;
    }
    return NO;
}

// BFS Safari AX window tree to find the visible web viewport frame (nearest enclosing AXScrollArea around AXWebArea,
// falling back to AXWebArea only when no AXScrollArea exists). In WebKit, AXWebArea covers the full scrolled document
// height while its parent AXScrollArea is the visible viewport clip rect.
static BOOL findWebAreaInAXWindow(AXUIElementRef axWin, CGRect *outFrame) {
    NSMutableArray *queue = [NSMutableArray arrayWithObject:(__bridge id)axWin];
    NSMutableArray *scrollParents = [NSMutableArray arrayWithObject:[NSNull null]];
    NSUInteger cursor = 0;
    int visited = 0;
    while (cursor < queue.count && visited < 250) {
        AXUIElementRef cur = (__bridge AXUIElementRef)queue[cursor];
        id curScroll = scrollParents[cursor];
        cursor++;
        visited++;
        BOOL isWeb = NO;
        BOOL isScroll = NO;
        CFTypeRef roleRef = NULL;
        if (AXUIElementCopyAttributeValue(cur, kAXRoleAttribute, &roleRef) == kAXErrorSuccess && roleRef) {
            NSString *r = (__bridge NSString *)roleRef;
            isWeb = [r isEqualToString:@"AXWebArea"];
            isScroll = [r isEqualToString:@"AXScrollArea"];
            CFRelease(roleRef);
        }
        if (isWeb) {
            // Walk direct AXParent chain first for nearest AXScrollArea.
            AXUIElementRef anc = cur;
            CFRetain(anc);
            for (int depth = 0; depth < 8; depth++) {
                CFTypeRef pRef = NULL;
                if (AXUIElementCopyAttributeValue(anc, kAXParentAttribute, &pRef) != kAXErrorSuccess || !pRef) break;
                CFRelease(anc);
                anc = (AXUIElementRef)pRef;
                CFTypeRef pRole = NULL;
                BOOL pIsScroll = NO;
                if (AXUIElementCopyAttributeValue(anc, kAXRoleAttribute, &pRole) == kAXErrorSuccess && pRole) {
                    pIsScroll = [(__bridge NSString *)pRole isEqualToString:@"AXScrollArea"];
                    CFRelease(pRole);
                }
                if (pIsScroll && axCopyPointSize(anc, outFrame)) {
                    CFRelease(anc);
                    return YES;
                }
            }
            CFRelease(anc);
            if (curScroll != [NSNull null] && axCopyPointSize((__bridge AXUIElementRef)curScroll, outFrame)) {
                return YES;
            }
            if (axCopyPointSize(cur, outFrame)) return YES;
        }
        id nextScroll = isScroll ? (__bridge id)cur : curScroll;
        CFTypeRef kidsRef = NULL;
        if (AXUIElementCopyAttributeValue(cur, kAXChildrenAttribute, &kidsRef) == kAXErrorSuccess && kidsRef) {
            NSArray *kids = CFBridgingRelease(kidsRef);
            for (id k in kids) {
                if (queue.count < 300) {
                    [queue addObject:k];
                    [scrollParents addObject:nextScroll];
                }
            }
        }
    }
    return NO;
}

// H4: Unambiguously selects the exact Safari AX window, verifies AXRaise + frontmost + kAXFocusedWindowAttribute, and optionally reads live AXWebArea.
static BOOL raiseSafariWindowAndReadWebArea(pid_t safariPid, int winIdx1Based, NSString *titleHint, BOOL strictIdentity, BOOL doRaise, CGRect *outWebArea, NSString **errOut) {
    if (safariPid <= 0 || !AXIsProcessTrusted()) {
        if (errOut) *errOut = @"Accessibility permission or running Safari PID missing.";
        return NO;
    }
    AXUIElementRef axApp = AXUIElementCreateApplication(safariPid);
    if (!axApp) {
        if (errOut) *errOut = @"Failed to create AXUIElement for Safari.";
        return NO;
    }
    AXUIElementSetMessagingTimeout(axApp, 0.8);
    CFTypeRef winsRef = NULL;
    if (AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute, &winsRef) != kAXErrorSuccess || !winsRef) {
        CFRelease(axApp);
        if (errOut) *errOut = @"Failed to enumerate Safari AX windows.";
        return NO;
    }
    NSArray *axWins = CFBridgingRelease(winsRef);
    if (axWins.count == 0) {
        CFRelease(axApp);
        if (errOut) *errOut = @"Safari has no open AX windows.";
        return NO;
    }

    AXUIElementRef chosen = NULL;
    if (titleHint.length > 0) {
        NSMutableArray *exact = [NSMutableArray array];
        for (id wObj in axWins) {
            AXUIElementRef wEl = (__bridge AXUIElementRef)wObj;
            CFTypeRef tRef = NULL;
            if (AXUIElementCopyAttributeValue(wEl, kAXTitleAttribute, &tRef) == kAXErrorSuccess && tRef) {
                NSString *wt = CFBridgingRelease(tRef);
                if (windowTitleMatchesExact(wt, titleHint)) [exact addObject:wObj];
            }
        }
        if (exact.count == 1) {
            chosen = (__bridge AXUIElementRef)exact[0];
        } else if (exact.count > 1 && strictIdentity) {
            CFRelease(axApp);
            if (errOut) *errOut = [NSString stringWithFormat:@"Ambiguous Safari AX window for title '%@' (%lu matches).", titleHint, (unsigned long)exact.count];
            return NO;
        } else if (exact.count > 1) {
            chosen = (__bridge AXUIElementRef)exact[0];
        }
    }
    if (!chosen) {
        if (axWins.count == 1) {
            chosen = (__bridge AXUIElementRef)axWins[0];
        } else if (strictIdentity) {
            CFRelease(axApp);
            if (errOut) *errOut = [NSString stringWithFormat:@"Could not uniquely match Safari AX window for '%@' across %lu windows.", titleHint ?: @"", (unsigned long)axWins.count];
            return NO;
        } else {
            NSInteger idx = winIdx1Based - 1;
            if (idx >= 0 && idx < (NSInteger)axWins.count) chosen = (__bridge AXUIElementRef)axWins[idx];
        }
    }
    if (!chosen) {
        CFRelease(axApp);
        if (errOut) *errOut = @"Target Safari AX window not found.";
        return NO;
    }
    if (doRaise) {
        BOOL alreadyFocused = NO;
        if (isSafariFrontmost(safariPid)) {
            CFTypeRef focRef = NULL;
            if (AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute, &focRef) == kAXErrorSuccess && focRef) {
                alreadyFocused = CFEqual(focRef, chosen);
                CFRelease(focRef);
            }
        }
        if (!alreadyFocused) {
            AXError rErr = AXUIElementPerformAction(chosen, kAXRaiseAction);
            if (rErr != kAXErrorSuccess) {
                CFRelease(axApp);
                if (errOut) *errOut = [NSString stringWithFormat:@"AXRaise failed for target Safari window (AXError %d).", (int)rErr];
                return NO;
            }
            (void)AXUIElementSetAttributeValue(chosen, kAXMainAttribute, kCFBooleanTrue);
            (void)AXUIElementSetAttributeValue(axApp, kAXFrontmostAttribute, kCFBooleanTrue);
            NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:safariPid];
            if (app) [app activateWithOptions:0];

            if (strictIdentity) {
                BOOL verifiedFocus = NO;
                for (int attempt = 0; attempt < 15; attempt++) {
                    if (attempt > 0) usleep(10000);
                    if (!isSafariFrontmost(safariPid)) continue;
                    CFTypeRef focRef = NULL;
                    if (AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute, &focRef) == kAXErrorSuccess && focRef) {
                        BOOL eq = CFEqual(focRef, chosen);
                        CFRelease(focRef);
                        if (eq) { verifiedFocus = YES; break; }
                    }
                }
                if (!verifiedFocus) {
                    CFRelease(axApp);
                    if (errOut) *errOut = @"Target Safari window did not become the verified focused window after AXRaise.";
                    return NO;
                }
            }
        }
    }
    BOOL ok = YES;
    if (outWebArea) {
        ok = findWebAreaInAXWindow(chosen, outWebArea);
        if (!ok && errOut) *errOut = @"Could not read AXWebArea bounds from target Safari window.";
    }
    CFRelease(axApp);
    return ok;
}

static BOOL viewportToScreenPointChecked(CGRect winBounds, BOOL hasWebArea, CGRect webArea, NSDictionary *vr, CGPoint *outPt, NSString **errOut) {
    double vx = [vr[@"vx"] doubleValue];
    double vy = [vr[@"vy"] doubleValue];
    double innerW = MAX(1.0, [vr[@"innerW"] doubleValue]);
    double innerH = MAX(1.0, [vr[@"innerH"] doubleValue]);
    if (vx < 0 || vy < 0 || vx > innerW || vy > innerH) {
        if (errOut) *errOut = [NSString stringWithFormat:@"Target point (%.0f, %.0f) is outside viewport (%.0fx%.0f).", vx, vy, innerW, innerH];
        return NO;
    }
    CGPoint pt;
    CGRect clipRect;
    if (hasWebArea && webArea.size.width > 50 && webArea.size.height > 50) {
        double sx = webArea.size.width / innerW;
        double sy = webArea.size.height / innerH;
        double maxScale = MAX(sx, sy);
        if (sx < 0.25 || sx > 4.0 || sy < 0.25 || sy > 4.0 || fabs(sx - sy) > 0.15 * maxScale) {
            if (errOut) *errOut = [NSString stringWithFormat:@"Viewport scale mismatch (sx=%.3f sy=%.3f for viewport %.0fx%.0f vs inner %.0fx%.0f); aborting OS pointer action.", sx, sy, webArea.size.width, webArea.size.height, innerW, innerH];
            return NO;
        }
        pt = CGPointMake(webArea.origin.x + vx * sx, webArea.origin.y + vy * sy);
        clipRect = webArea;
    } else {
        double chromeH = MAX(0.0, winBounds.size.height - innerH);
        double sideW = MAX(0.0, winBounds.size.width - innerW);
        pt = CGPointMake(winBounds.origin.x + sideW + vx, winBounds.origin.y + chromeH + vy);
        clipRect = winBounds;
    }
    if (!CGRectContainsPoint(CGRectInset(clipRect, -1.0, -1.0), pt)) {
        if (errOut) *errOut = @"Mapped screen point falls outside verified Safari window/web-area bounds.";
        return NO;
    }
    *outPt = pt;
    return YES;
}

static BOOL currentCursorLocation(CGPoint *outPt) {
    CGEventRef ev = CGEventCreate(NULL);
    if (!ev) return NO;
    if (outPt) *outPt = CGEventGetLocation(ev);
    CFRelease(ev);
    return YES;
}

static BOOL cgMoveTo(CGPoint pt) {
    CGEventRef ev = CGEventCreateMouseEvent(NULL, kCGEventMouseMoved, pt, kCGMouseButtonLeft);
    if (!ev) return NO;
    CGEventPost(kCGHIDEventTap, ev);
    CFRelease(ev);
    return YES;
}

static BOOL restoreOsFocusAndCursor(pid_t prevPid, pid_t safariPid, BOOL restoreCursor, CGPoint prevCursor, BOOL settled, BOOL waitLateActivate) {
    if (settled) usleep(40000);
    // Check live AX frontmost AFTER the settle sleep so we never snatch focus if the user switched apps
    // (or a posted event opened another app/sheet). On early error exits after activation was sent,
    // wait briefly if activation is still in flight from prevPid -> safariPid.
    BOOL safariFront = isAppFrontmostLiveAX(safariPid);
    if (!safariFront && waitLateActivate && !settled && prevPid > 0 && prevPid != safariPid) {
        for (int attempt = 0; attempt < 6; attempt++) {
            pid_t cur = frontmostAppPid();
            if (cur == safariPid) { safariFront = YES; break; }
            if (cur > 0 && cur != prevPid) return NO;
            usleep(10000);
        }
        if (!safariFront) safariFront = isAppFrontmostLiveAX(safariPid);
    }
    if (!safariFront) return NO;
    if (restoreCursor) (void)CGWarpMouseCursorPosition(prevCursor);
    return restoreFrontmostApp(prevPid, safariPid);
}

static BOOL cgClickAt(CGPoint pt, BOOL rightClick, BOOL doubleClick) {
    CGEventType downType = rightClick ? kCGEventRightMouseDown : kCGEventLeftMouseDown;
    CGEventType upType = rightClick ? kCGEventRightMouseUp : kCGEventLeftMouseUp;
    CGMouseButton btn = rightClick ? kCGMouseButtonRight : kCGMouseButtonLeft;
    if (!cgMoveTo(pt)) return NO;
    usleep(12000);
    int clicks = doubleClick ? 2 : 1;
    for (int c = 1; c <= clicks; c++) {
        CGEventRef down = CGEventCreateMouseEvent(NULL, downType, pt, btn);
        CGEventRef up = CGEventCreateMouseEvent(NULL, upType, pt, btn);
        if (!down || !up) {
            if (down) CFRelease(down);
            if (up) CFRelease(up);
            return NO;
        }
        CGEventSetIntegerValueField(down, kCGMouseEventClickState, c);
        CGEventSetIntegerValueField(up, kCGMouseEventClickState, c);
        CGEventPost(kCGHIDEventTap, down);
        CFRelease(down);
        usleep(15000);
        CGEventPost(kCGHIDEventTap, up);
        CFRelease(up);
        if (c < clicks) usleep(25000);
    }
    return YES;
}

static BOOL cgDragBetween(CGPoint from, CGPoint to, int steps) {
    int n = steps < 2 ? 10 : (steps > 60 ? 60 : steps);
    if (!cgMoveTo(from)) return NO;
    usleep(15000);
    CGEventRef down = CGEventCreateMouseEvent(NULL, kCGEventLeftMouseDown, from, kCGMouseButtonLeft);
    CGEventRef up = CGEventCreateMouseEvent(NULL, kCGEventLeftMouseUp, to, kCGMouseButtonLeft);
    if (!down || !up) {
        if (down) CFRelease(down);
        if (up) CFRelease(up);
        return NO;
    }
    CGEventPost(kCGHIDEventTap, down);
    CFRelease(down);
    usleep(20000);
    BOOL ok = YES;
    for (int i = 1; i <= n; i++) {
        double frac = (double)i / (double)n;
        CGPoint p = CGPointMake(from.x + (to.x - from.x) * frac, from.y + (to.y - from.y) * frac);
        CGEventRef drag = CGEventCreateMouseEvent(NULL, kCGEventLeftMouseDragged, p, kCGMouseButtonLeft);
        if (!drag) { ok = NO; break; }
        CGEventPost(kCGHIDEventTap, drag);
        CFRelease(drag);
        usleep(12000);
    }
    // Always post matching LeftMouseUp once Down was posted
    CGEventPost(kCGHIDEventTap, up);
    CFRelease(up);
    return ok;
}

static BOOL cgTypeUnicode(NSString *text) {
    NSUInteger len = text.length;
    for (NSUInteger i = 0; i < len; i++) {
        UniChar chars[2];
        UniCharCount count = 1;
        chars[0] = [text characterAtIndex:i];
        if (chars[0] >= 0xD800 && chars[0] <= 0xDBFF && i + 1 < len) {
            UniChar low = [text characterAtIndex:i + 1];
            if (low >= 0xDC00 && low <= 0xDFFF) {
                chars[1] = low;
                count = 2;
                i++;
            }
        }
        CGEventRef down = CGEventCreateKeyboardEvent(NULL, 0, true);
        CGEventRef up = CGEventCreateKeyboardEvent(NULL, 0, false);
        if (!down || !up) {
            if (down) CFRelease(down);
            if (up) CFRelease(up);
            return NO;
        }
        CGEventKeyboardSetUnicodeString(down, count, chars);
        CGEventKeyboardSetUnicodeString(up, count, chars);
        CGEventPost(kCGHIDEventTap, down);
        CGEventPost(kCGHIDEventTap, up);
        CFRelease(down);
        CFRelease(up);
        usleep(4000);
    }
    return YES;
}

static BOOL captureWindowPngViaSCK(uint32_t wid, NSString *outPath) {
    if (@available(macOS 14.0, *)) {
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        __block SCWindow *targetWin = nil;
        [SCShareableContent getShareableContentExcludingDesktopWindows:NO onScreenWindowsOnly:YES completionHandler:^(SCShareableContent *content, NSError *error) {
            if (!error && content) {
                for (SCWindow *w in content.windows) {
                    if (w.windowID == wid) { targetWin = w; break; }
                }
            }
            dispatch_semaphore_signal(sem);
        }];
        if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC))) != 0 || !targetWin) {
            return NO;
        }
        SCContentFilter *filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:targetWin];
        SCStreamConfiguration *cfg = [SCStreamConfiguration new];
        CGRect rect = filter.contentRect;
        if (rect.size.width < 1 || rect.size.height < 1) rect = targetWin.frame;
        float scale = filter.pointPixelScale;
        if (scale <= 0.0f) scale = 2.0f;
        cfg.width = (size_t)MAX(1, llround(rect.size.width * scale));
        cfg.height = (size_t)MAX(1, llround(rect.size.height * scale));
        cfg.showsCursor = NO;
        cfg.scalesToFit = YES;
        cfg.ignoreShadowsSingleWindow = YES;

        dispatch_semaphore_t capSem = dispatch_semaphore_create(0);
        NSLock *ownLock = [NSLock new];
        __block CGImageRef captured = NULL;
        __block BOOL timedOut = NO;
        [SCScreenshotManager captureImageWithFilter:filter configuration:cfg completionHandler:^(CGImageRef image, NSError *error) {
            [ownLock lock];
            if (!timedOut && !error && image) {
                captured = CGImageRetain(image);
            }
            [ownLock unlock];
            dispatch_semaphore_signal(capSem);
        }];
        long waitRc = dispatch_semaphore_wait(capSem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)));
        CGImageRef imgToWrite = NULL;
        [ownLock lock];
        if (waitRc == 0) {
            imgToWrite = captured;
            captured = NULL;
        } else {
            timedOut = YES;
            if (captured) { CGImageRelease(captured); captured = NULL; }
        }
        [ownLock unlock];
        if (!imgToWrite) return NO;

        NSURL *outUrl = [NSURL fileURLWithPath:outPath];
        CGImageDestinationRef dst = CGImageDestinationCreateWithURL((__bridge CFURLRef)outUrl, CFSTR("public.png"), 1, NULL);
        BOOL ok = NO;
        if (dst) {
            CGImageDestinationAddImage(dst, imgToWrite, NULL);
            ok = CGImageDestinationFinalize(dst);
            CFRelease(dst);
        }
        CGImageRelease(imgToWrite);
        return ok;
    }
    return NO;
}

static BOOL captureWindowPng(uint32_t wid, NSString *outPath, NSString **errOut) {
    if (captureWindowPngViaSCK(wid, outPath)) {
        return YES;
    }
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/sbin/screencapture"];
    task.arguments = @[@"-x", @"-o", @"-l", [NSString stringWithFormat:@"%u", wid], outPath];
    NSPipe *errPipe = [NSPipe pipe];
    task.standardError = errPipe;
    NSError *launchErr = nil;
    if (![task launchAndReturnError:&launchErr]) {
        if (errOut) *errOut = [NSString stringWithFormat:@"Failed to run screencapture: %@", launchErr.localizedDescription];
        return NO;
    }
    [task waitUntilExit];
    if (task.terminationStatus != 0) {
        NSData *ed = [errPipe.fileHandleForReading readDataToEndOfFile];
        NSString *es = [[[NSString alloc] initWithData:ed encoding:NSUTF8StringEncoding] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (errOut) *errOut = [NSString stringWithFormat:@"screencapture failed (rc=%d): %@", task.terminationStatus, es];
        return NO;
    }
    return YES;
}

// Per-tile exact stitching: strips top chrome on tiles > 0 AND bottom chrome/toolbar on ALL tiles (M8 + M13).
static BOOL stitchTilesVertical(NSArray<NSString *> *tilePaths, int topCropPx, int bottomCropPx, NSArray<NSNumber *> *deltasPx, NSString *outPath, int *outW, int *outH, NSString **errOut) {
    if (tilePaths.count == 0) {
        if (errOut) *errOut = @"No tiles to stitch";
        return NO;
    }
    NSMutableArray *images = [NSMutableArray arrayWithCapacity:tilePaths.count];
    size_t maxW = 0, totalH = 0;
    NSMutableArray<NSNumber *> *heights = [NSMutableArray arrayWithCapacity:tilePaths.count];
    NSMutableArray<NSNumber *> *srcYs = [NSMutableArray arrayWithCapacity:tilePaths.count];

    for (NSUInteger i = 0; i < tilePaths.count; i++) {
        NSURL *u = [NSURL fileURLWithPath:tilePaths[i]];
        CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)u, NULL);
        if (!src) {
            if (errOut) *errOut = [NSString stringWithFormat:@"Failed to open tile %lu: %@", (unsigned long)i, tilePaths[i]];
            return NO;
        }
        CGImageRef img = CGImageSourceCreateImageAtIndex(src, 0, NULL);
        CFRelease(src);
        if (!img) {
            if (errOut) *errOut = [NSString stringWithFormat:@"Failed to decode tile %lu PNG", (unsigned long)i];
            return NO;
        }
        size_t iw = CGImageGetWidth(img);
        size_t ih = CGImageGetHeight(img);
        if (iw == 0 || ih == 0) {
            CGImageRelease(img);
            if (errOut) *errOut = @"Zero-dimension tile PNG";
            return NO;
        }
        size_t cropBot = (size_t)MAX(0, MIN((int)ih - 1, bottomCropPx));
        size_t contentBottom = ih - cropBot;
        size_t cropTop = (i == 0) ? 0 : (size_t)MAX(0, MIN((int)contentBottom - 1, topCropPx));
        size_t usableH = contentBottom - cropTop;
        if (i > 0 && i < deltasPx.count) {
            int dpx = [deltasPx[i] intValue];
            if (dpx <= 0) {
                CGImageRelease(img);
                continue;
            }
            if ((size_t)dpx < usableH) {
                // Keep bottom dpx pixels of the VIEWPORT content area (excluding bottom toolbar!)
                cropTop = contentBottom - (size_t)dpx;
                usableH = (size_t)dpx;
            }
        }
        [images addObject:(__bridge_transfer id)img];
        [heights addObject:@(usableH)];
        [srcYs addObject:@(cropTop)];
        if (iw > maxW) maxW = iw;
        totalH += usableH;
    }
    if (images.count == 0 || maxW == 0 || totalH == 0) {
        if (errOut) *errOut = @"Empty stitched canvas";
        return NO;
    }

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(NULL, maxW, totalH, 8, maxW * 4, cs, kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(cs);
    if (!ctx) {
        if (errOut) *errOut = @"Failed to create stitch bitmap context";
        return NO;
    }

    size_t curY = totalH;
    for (NSUInteger i = 0; i < images.count; i++) {
        CGImageRef full = (__bridge CGImageRef)images[i];
        size_t iw = CGImageGetWidth(full);
        size_t cropTop = [srcYs[i] unsignedLongValue];
        size_t keepH = [heights[i] unsignedLongValue];
        CGImageRef cropped = CGImageCreateWithImageInRect(full, CGRectMake(0, (CGFloat)cropTop, (CGFloat)iw, (CGFloat)keepH));
        if (!cropped) {
            CGContextRelease(ctx);
            if (errOut) *errOut = @"Failed to crop tile slice";
            return NO;
        }
        curY -= keepH;
        CGContextDrawImage(ctx, CGRectMake(0, (CGFloat)curY, (CGFloat)iw, (CGFloat)keepH), cropped);
        CGImageRelease(cropped);
    }

    CGImageRef stitched = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    if (!stitched) {
        if (errOut) *errOut = @"Failed to create final stitched CGImage";
        return NO;
    }

    NSURL *outUrl = [NSURL fileURLWithPath:outPath];
    CGImageDestinationRef dst = CGImageDestinationCreateWithURL((__bridge CFURLRef)outUrl, CFSTR("public.png"), 1, NULL);
    if (!dst) {
        CGImageRelease(stitched);
        if (errOut) *errOut = @"Failed to open output PNG destination";
        return NO;
    }
    CGImageDestinationAddImage(dst, stitched, NULL);
    BOOL ok = CGImageDestinationFinalize(dst);
    CFRelease(dst);
    if (outW) *outW = (int)CGImageGetWidth(stitched);
    if (outH) *outH = (int)CGImageGetHeight(stitched);
    CGImageRelease(stitched);
    if (!ok && errOut) *errOut = @"CGImageDestinationFinalize failed";
    return ok;
}

static BOOL readPngDimensions(NSString *path, int *w, int *h) {
    NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!fh) return NO;
    NSData *hdr = [fh readDataOfLength:24];
    [fh closeFile];
    if (hdr.length < 24) return NO;
    const uint8_t *b = hdr.bytes;
    if (b[0] != 0x89 || b[1] != 0x50 || b[2] != 0x4E || b[3] != 0x47) return NO;
    *w = ((int)b[16] << 24) | ((int)b[17] << 16) | ((int)b[18] << 8) | (int)b[19];
    *h = ((int)b[20] << 24) | ((int)b[21] << 16) | ((int)b[22] << 8) | (int)b[23];
    return YES;
}

// Upfront strict per-operation schema validator for batch steps (H2 + H6 + H10).
// Guarantees no NSNull/NSArray/NSDictionary ever reaches doubleValue/integerValue/string formatting.
static BOOL validateBatchSteps(NSArray *steps, NSString **errOut, NSInteger *badStepOut) {
    NSSet *knownOps = [NSSet setWithArray:@[
        @"sleep", @"navigate", @"back", @"forward", @"reload", @"click", @"fill",
        @"select", @"press", @"scroll", @"upload", @"wait", @"net", @"eval", @"read", @"snapshot"
    ]];
    NSSet *netActions = [NSSet setWithArray:@[@"start", @"read", @"stop", @"clear"]];
    NSArray *boolKeys = @[@"allowSubmit", @"css", @"fallbackCss", @"literalText", @"strict", @"heal", @"double", @"doubleClick", @"skipIfVerified", @"interactiveOnly", @"interactive", @"diff", @"compact", @"links", @"forms", @"buttons", @"main", @"meta", @"captureBodies", @"clear"];
    NSArray *strKeys = @[@"url", @"js", @"expr", @"verify", @"ref", @"query", @"text", @"selector", @"scope", @"find", @"grep", @"fallback", @"target", @"dir", @"key", @"click", @"press", @"path", @"action", @"filter"];
    NSDictionary<NSString *, NSArray<NSNumber *> *> *numBounds = @{
        @"seconds":       @[@0.0, @300.0],
        @"timeout":       @[@0.01, @300.0],
        @"verifyTimeout": @[@0.01, @300.0],
        @"interval":      @[@0.005, @30.0],
        @"waitMs":        @[@0.0, @60000.0],
        @"px":            @[@(-100000.0), @100000.0],
        @"max":           @[@0.0, @500000.0],
        @"maxText":       @[@0.0, @500000.0],
        @"maxRefs":       @[@1.0, @5000.0],
        @"context":       @[@0.0, @20.0],
        @"count":         @[@1.0, @200.0],
    };

    for (NSUInteger i = 0; i < steps.count; i++) {
        id item = steps[i];
        if (![item isKindOfClass:[NSDictionary class]]) {
            if (badStepOut) *badStepOut = (NSInteger)i;
            if (errOut) *errOut = [NSString stringWithFormat:@"Batch step %lu must be a JSON object.", (unsigned long)i];
            return NO;
        }
        NSDictionary *s = (NSDictionary *)item;
        id opObj = s[@"op"];
        if (![opObj isKindOfClass:[NSString class]] || ![knownOps containsObject:opObj]) {
            if (badStepOut) *badStepOut = (NSInteger)i;
            if (errOut) *errOut = [NSString stringWithFormat:@"Unknown or invalid batch op at step %lu: %@", (unsigned long)i, opObj ?: @"(null)"];
            return NO;
        }
        NSString *op = (NSString *)opObj;

        for (NSString *bk in boolKeys) {
            if (s[bk] != nil && !isStrictJsonBool(s[bk])) {
                if (badStepOut) *badStepOut = (NSInteger)i;
                if (errOut) *errOut = [NSString stringWithFormat:@"Step %lu field '%@' must be a JSON boolean.", (unsigned long)i, bk];
                return NO;
            }
        }
        for (NSString *sk in strKeys) {
            if (s[sk] != nil && ![s[sk] isKindOfClass:[NSString class]]) {
                if (badStepOut) *badStepOut = (NSInteger)i;
                if (errOut) *errOut = [NSString stringWithFormat:@"Step %lu field '%@' must be a JSON string.", (unsigned long)i, sk];
                return NO;
            }
        }
        for (NSString *nk in numBounds) {
            id nv = s[nk];
            if (nv != nil) {
                if (!isStrictJsonNumber(nv)) {
                    if (badStepOut) *badStepOut = (NSInteger)i;
                    if (errOut) *errOut = [NSString stringWithFormat:@"Step %lu field '%@' must be a finite JSON number.", (unsigned long)i, nk];
                    return NO;
                }
                double dv = [(NSNumber *)nv doubleValue];
                double lo = [numBounds[nk][0] doubleValue];
                double hi = [numBounds[nk][1] doubleValue];
                if (dv < lo || dv > hi) {
                    if (badStepOut) *badStepOut = (NSInteger)i;
                    if (errOut) *errOut = [NSString stringWithFormat:@"Step %lu field '%@' (%g) out of allowed range [%g, %g].", (unsigned long)i, nk, dv, lo, hi];
                    return NO;
                }
            }
        }
        if (s[@"count"] != nil) {
            if (!([op isEqualToString:@"click"] || [op isEqualToString:@"press"])) {
                if (badStepOut) *badStepOut = (NSInteger)i;
                if (errOut) *errOut = [NSString stringWithFormat:@"Step %lu op '%@' does not support 'count'.", (unsigned long)i, op];
                return NO;
            }
            double cv = [(NSNumber *)s[@"count"] doubleValue];
            if (floor(cv) != cv) {
                if (badStepOut) *badStepOut = (NSInteger)i;
                if (errOut) *errOut = [NSString stringWithFormat:@"Step %lu field 'count' must be an integer between 1 and 200.", (unsigned long)i];
                return NO;
            }
            if (cv > 1.0 && isStrictJsonTrue(s[@"allowSubmit"])) {
                if (badStepOut) *badStepOut = (NSInteger)i;
                if (errOut) *errOut = [NSString stringWithFormat:@"Step %lu field 'count' > 1 cannot be combined with allowSubmit.", (unsigned long)i];
                return NO;
            }
        }
        if (s[@"values"] != nil) {
            if (![s[@"values"] isKindOfClass:[NSDictionary class]]) {
                if (badStepOut) *badStepOut = (NSInteger)i;
                if (errOut) *errOut = [NSString stringWithFormat:@"Step %lu field 'values' must be a JSON object.", (unsigned long)i];
                return NO;
            }
            for (id k in (NSDictionary *)s[@"values"]) {
                id v = ((NSDictionary *)s[@"values"])[k];
                if (![k isKindOfClass:[NSString class]] ||
                    [[(NSString *)k stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] length] == 0 ||
                    !([v isKindOfClass:[NSString class]] || [v isKindOfClass:[NSNumber class]])) {
                    if (badStepOut) *badStepOut = (NSInteger)i;
                    if (errOut) *errOut = [NSString stringWithFormat:@"Step %lu 'values' keys must be non-empty strings and values must be string/number/boolean primitives.", (unsigned long)i];
                    return NO;
                }
            }
        }
        if (s[@"files"] != nil) {
            if (![s[@"files"] isKindOfClass:[NSDictionary class]]) {
                if (badStepOut) *badStepOut = (NSInteger)i;
                if (errOut) *errOut = [NSString stringWithFormat:@"Step %lu field 'files' must be a JSON object.", (unsigned long)i];
                return NO;
            }
            for (id k in (NSDictionary *)s[@"files"]) {
                id v = ((NSDictionary *)s[@"files"])[k];
                if (![k isKindOfClass:[NSString class]] ||
                    [[(NSString *)k stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] length] == 0 ||
                    ![v isKindOfClass:[NSString class]] || [(NSString *)v length] == 0) {
                    if (badStepOut) *badStepOut = (NSInteger)i;
                    if (errOut) *errOut = [NSString stringWithFormat:@"Step %lu 'files' keys and values must be non-empty strings.", (unsigned long)i];
                    return NO;
                }
            }
        }
        if (s[@"checks"] != nil) {
            if (![s[@"checks"] isKindOfClass:[NSArray class]]) {
                if (badStepOut) *badStepOut = (NSInteger)i;
                if (errOut) *errOut = [NSString stringWithFormat:@"Step %lu field 'checks' must be a JSON array.", (unsigned long)i];
                return NO;
            }
            for (id c in (NSArray *)s[@"checks"]) {
                if (![c isKindOfClass:[NSString class]] ||
                    [[(NSString *)c stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] length] == 0) {
                    if (badStepOut) *badStepOut = (NSInteger)i;
                    if (errOut) *errOut = [NSString stringWithFormat:@"Step %lu 'checks' elements must be non-empty strings.", (unsigned long)i];
                    return NO;
                }
            }
        }
        if (s[@"modifiers"] != nil) {
            if (![s[@"modifiers"] isKindOfClass:[NSDictionary class]]) {
                if (badStepOut) *badStepOut = (NSInteger)i;
                if (errOut) *errOut = [NSString stringWithFormat:@"Step %lu field 'modifiers' must be a JSON object.", (unsigned long)i];
                return NO;
            }
            for (id mk in (NSDictionary *)s[@"modifiers"]) {
                id mv = ((NSDictionary *)s[@"modifiers"])[mk];
                if (![mk isKindOfClass:[NSString class]] || !isStrictJsonBool(mv)) {
                    if (badStepOut) *badStepOut = (NSInteger)i;
                    if (errOut) *errOut = [NSString stringWithFormat:@"Step %lu 'modifiers' values must be JSON booleans.", (unsigned long)i];
                    return NO;
                }
            }
        }

        // Per-op required fields
        if ([op isEqualToString:@"navigate"] && [(NSString *)s[@"url"] length] == 0) {
            if (badStepOut) *badStepOut = (NSInteger)i;
            if (errOut) *errOut = [NSString stringWithFormat:@"Step %lu 'navigate' requires non-empty string 'url'.", (unsigned long)i];
            return NO;
        }
        if ([op isEqualToString:@"eval"] && s[@"js"] == nil) {
            if (badStepOut) *badStepOut = (NSInteger)i;
            if (errOut) *errOut = [NSString stringWithFormat:@"Step %lu 'eval' requires string 'js'.", (unsigned long)i];
            return NO;
        }
        if ([op isEqualToString:@"wait"] && [(NSString *)s[@"expr"] length] == 0) {
            if (badStepOut) *badStepOut = (NSInteger)i;
            if (errOut) *errOut = [NSString stringWithFormat:@"Step %lu 'wait' requires non-empty string 'expr'.", (unsigned long)i];
            return NO;
        }
        if ([op isEqualToString:@"click"] &&
            [(NSString *)s[@"ref"] length] == 0 && [(NSString *)s[@"query"] length] == 0 &&
            [(NSString *)s[@"text"] length] == 0 && [(NSString *)s[@"selector"] length] == 0) {
            if (badStepOut) *badStepOut = (NSInteger)i;
            if (errOut) *errOut = [NSString stringWithFormat:@"Step %lu 'click' requires ref/query/text/selector.", (unsigned long)i];
            return NO;
        }
        if ([op isEqualToString:@"select"]) {
            if ([(NSString *)s[@"ref"] length] == 0 && [(NSString *)s[@"target"] length] == 0 && [(NSString *)s[@"selector"] length] == 0) {
                if (badStepOut) *badStepOut = (NSInteger)i;
                if (errOut) *errOut = [NSString stringWithFormat:@"Step %lu 'select' requires ref/target/selector.", (unsigned long)i];
                return NO;
            }
            if (s[@"value"] == nil || !([s[@"value"] isKindOfClass:[NSString class]] || isStrictJsonNumber(s[@"value"]))) {
                if (badStepOut) *badStepOut = (NSInteger)i;
                if (errOut) *errOut = [NSString stringWithFormat:@"Step %lu 'select' requires string or number 'value'.", (unsigned long)i];
                return NO;
            }
        }
        if ([op isEqualToString:@"press"] && [(NSString *)s[@"key"] length] == 0) {
            if (badStepOut) *badStepOut = (NSInteger)i;
            if (errOut) *errOut = [NSString stringWithFormat:@"Step %lu 'press' requires non-empty string 'key'.", (unsigned long)i];
            return NO;
        }
        if ([op isEqualToString:@"upload"] && [(NSString *)s[@"path"] length] == 0) {
            if (badStepOut) *badStepOut = (NSInteger)i;
            if (errOut) *errOut = [NSString stringWithFormat:@"Step %lu 'upload' requires non-empty string 'path'.", (unsigned long)i];
            return NO;
        }
        if ([op isEqualToString:@"net"] && s[@"action"] != nil && ![netActions containsObject:s[@"action"]]) {
            if (badStepOut) *badStepOut = (NSInteger)i;
            if (errOut) *errOut = [NSString stringWithFormat:@"Step %lu 'net' action must be start|read|stop|clear.", (unsigned long)i];
            return NO;
        }
    }
    return YES;
}

// MARK: - Flag-Order-Independent Argument Parser & Usage

typedef struct {
    __unsafe_unretained NSArray<NSString *> *pos;
} ParsedArgsRef;

static NSMutableArray<NSString *> *parseCmdArgs(
    NSArray<NSString *> *args,
    NSUInteger startIdx,
    NSSet<NSString *> *boolFlags,
    NSSet<NSString *> *valueFlags,
    BOOL allowWinTab,
    NSMutableSet<NSString *> *outBools,
    NSMutableDictionary<NSString *, NSString *> *outValues,
    NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *outMulti,
    NSString **errOut
) {
    NSMutableArray<NSString *> *pos = [NSMutableArray array];
    NSString *winArg = nil, *tabArg = nil;
    BOOL afterDashDash = NO;
    for (NSUInteger i = startIdx; i < args.count; i++) {
        NSString *a = args[i];
        if (!afterDashDash && [a isEqualToString:@"--"]) {
            afterDashDash = YES;
            continue;
        }
        if (!afterDashDash && allowWinTab && ([a isEqualToString:@"--window"] || [a isEqualToString:@"--tab"])) {
            if (i + 1 >= args.count) {
                if (errOut) *errOut = [NSString stringWithFormat:@"Missing value for %@", a];
                return nil;
            }
            if ([a isEqualToString:@"--window"]) winArg = args[++i];
            else tabArg = args[++i];
            continue;
        }
        if (!afterDashDash && [boolFlags containsObject:a]) {
            [outBools addObject:a];
            continue;
        }
        if (!afterDashDash && [valueFlags containsObject:a]) {
            if (i + 1 >= args.count) {
                if (errOut) *errOut = [NSString stringWithFormat:@"Missing value for %@", a];
                return nil;
            }
            NSString *val = args[++i];
            if (outValues) outValues[a] = val;
            if (outMulti) {
                NSMutableArray *arr = outMulti[a];
                if (!arr) { arr = [NSMutableArray array]; outMulti[a] = arr; }
                [arr addObject:val];
            }
            continue;
        }
        if (!afterDashDash && [a hasPrefix:@"-"] && a.length > 1) {
            const char *cs = a.UTF8String;
            char *end = NULL;
            (void)strtod(cs, &end);
            if (!(end && *end == '\0')) {
                if (errOut) *errOut = [NSString stringWithFormat:@"Unknown flag: %@", a];
                return nil;
            }
        }
        [pos addObject:a];
    }
    if (allowWinTab && (winArg != nil || tabArg != nil)) {
        NSString *wStr = winArg.length > 0 ? winArg : @"1";
        NSString *tStr = tabArg.length > 0 ? tabArg : @"1";
        NSString *synth = [NSString stringWithFormat:@"%@:%@", wStr, tStr];
        [pos insertObject:synth atIndex:0];
    }
    return pos;
}

// Bracket/quote-aware KEY=VALUE splitter so CSS attribute selectors like
// `input[aria-label*="Inspect"]=https://...` split at the outer '=' rather than inside [...].
static BOOL splitKeyValuePair(NSString *pair, NSString **outKey, NSString **outVal) {
    if (!pair || pair.length < 2) return NO;
    NSUInteger len = pair.length;
    int bracketDepth = 0;
    unichar quote = 0;
    BOOL escaped = NO;
    NSUInteger splitIdx = NSNotFound;
    for (NSUInteger i = 0; i < len; i++) {
        unichar c = [pair characterAtIndex:i];
        if (escaped) { escaped = NO; continue; }
        if (c == '\\') { escaped = YES; continue; }
        if (quote != 0) {
            if (c == quote) quote = 0;
            continue;
        }
        if (c == '"' || c == '\'') { quote = c; continue; }
        if (c == '[') { bracketDepth++; continue; }
        if (c == ']' && bracketDepth > 0) { bracketDepth--; continue; }
        if (c == '=' && bracketDepth == 0) {
            splitIdx = i;
            break;
        }
    }
    if (splitIdx == NSNotFound || splitIdx < 1) return NO;
    if (outKey) *outKey = [pair substringToIndex:splitIdx];
    if (outVal) *outVal = [pair substringFromIndex:splitIdx + 1];
    return YES;
}

static NSString *buildWaitConditionExpr(NSString *waitExpr, NSString *waitText, NSString *waitSelector) {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (waitText.length > 0) {
        [parts addObject:[NSString stringWithFormat:
            @"((()=>{const needle=%@;"
            @"const boxOk=(el)=>{for(let cur=el;cur&&cur.nodeType===1;){"
            @"if(cur.hidden||(cur.localName==='dialog'&&!cur.open))return false;"
            @"try{if(getComputedStyle(cur).display==='none')return false;}catch(e){}"
            @"const p=cur.parentElement;if(p){cur=p;}else{const rn=cur.getRootNode?cur.getRootNode():null;cur=(rn&&rn.host)?rn.host:null;}}return true;};"
            @"const vis=(el)=>{if(!boxOk(el))return false;try{const v=getComputedStyle(el).visibility;if(v==='hidden'||v==='collapse')return false;}catch(e){}return true;};"
            @"const walk=(root)=>{if(!root)return false;"
            @"if(root.nodeType===9){const b=root.body||root.documentElement;if(b&&boxOk(b)&&String(b.innerText||'').indexOf(needle)!==-1)return true;}"
            @"else{if(root.host&&!boxOk(root.host))return false;const hostVis=!root.host||vis(root.host);"
            @"const ns=root.childNodes||[];for(let i=0;i<ns.length;i++){const n=ns[i];"
            @"if(n.nodeType===3){if(hostVis&&String(n.nodeValue||'').indexOf(needle)!==-1)return true;}"
            @"else if(n.nodeType===1){const g=(n.localName||'').toLowerCase();"
            @"if(g==='script'||g==='style'||g==='template'||g==='noscript')continue;"
            @"if(!boxOk(n))continue;"
            @"if(String(n.innerText||'').indexOf(needle)!==-1)return true;}}}"
            @"const all=root.querySelectorAll?root.querySelectorAll('*'):[];"
            @"for(let i=0;i<all.length;i++){const el=all[i];if(el.shadowRoot&&walk(el.shadowRoot))return true;"
            @"if(el.localName==='iframe'){try{if(vis(el)&&el.contentDocument&&walk(el.contentDocument))return true;}catch(e){}}}"
            @"return false;};return walk(document);})())",
            jsonStringLiteral(waitText)]];
    }
    if (waitSelector.length > 0) {
        [parts addObject:[NSString stringWithFormat:
            @"((()=>{const sel=%@;const walk=(root,d)=>{if(!root||d>8)return false;"
            @"try{if(root.querySelector&&root.querySelector(sel)!==null)return true;}catch(e){if(e&&e.name==='SyntaxError')return false;}"
            @"const all=root.querySelectorAll?root.querySelectorAll('*'):[];"
            @"for(let i=0;i<all.length;i++){const el=all[i];if(el.shadowRoot&&walk(el.shadowRoot,d+1))return true;"
            @"if((el.localName||'').toLowerCase()==='iframe'){try{if(el.contentDocument&&walk(el.contentDocument,d+1))return true;}catch(e){}}}"
            @"return false;};return walk(document,0);})())",
            jsonStringLiteral(waitSelector)]];
    }
    if (waitExpr.length > 0) {
        if (parts.count == 0) return waitExpr; // preserve raw truthy value return for single --wait-expr
        [parts addObject:[NSString stringWithFormat:@"Boolean(%@)", waitExpr]];
    }
    if (parts.count == 0) return nil;
    if (parts.count == 1) return parts[0];
    return [NSString stringWithFormat:@"(%@)", [parts componentsJoinedByString:@" && "]];
}

static BOOL parseStrictIntString(NSString *s, long long *out) {
    if (!s || s.length == 0) return NO;
    const char *cs = s.UTF8String;
    if (!cs || !*cs) return NO;
    char *end = NULL;
    errno = 0;
    long long v = strtoll(cs, &end, 10);
    if (errno == ERANGE || end == cs || *end != '\0') return NO;
    if (out) *out = v;
    return YES;
}

static BOOL validateLimitFlags(NSDictionary *vals, NSString **errOut) {
    for (NSString *k in @[@"--max", @"--max-text"]) {
        NSString *raw = vals[k];
        if (!raw) continue;
        long long v = 0;
        if (!parseStrictIntString(raw, &v) || v < 0) {
            if (errOut) *errOut = [NSString stringWithFormat:@"%@ must be an integer >= 0, got \"%@\"", k, raw];
            return NO;
        }
    }
    NSString *mr = vals[@"--max-refs"];
    if (mr) {
        long long v = 0;
        if (!parseStrictIntString(mr, &v) || v < 1) {
            if (errOut) *errOut = [NSString stringWithFormat:@"--max-refs must be an integer >= 1, got \"%@\"", mr];
            return NO;
        }
    }
    return YES;
}

static BOOL parseSafariSettle(NSDictionary *vals, BOOL *immediateOut, NSString **errOut) {
    if (!validateLimitFlags(vals, errOut)) return NO;
    NSString *s = vals[@"--settle"];
    if (s == nil || [s isEqualToString:@"adaptive"]) {
        if (immediateOut) *immediateOut = NO;
        return YES;
    }
    if ([s isEqualToString:@"immediate"]) {
        if (immediateOut) *immediateOut = YES;
        return YES;
    }
    if (errOut) *errOut = [NSString stringWithFormat:@"--settle must be 'immediate' or 'adaptive', got \"%@\"", s];
    return NO;
}

static BOOL resolveSafariWaitText(NSDictionary *vals, NSString **outText, NSString **errOut) {
    NSString *wt = vals[@"--wait-text"];
    NSString *wu = vals[@"--wait-until"];
    if (wu != nil && wu.length == 0) {
        if (errOut) *errOut = @"--wait-until requires non-empty text";
        return NO;
    }
    if (wt != nil && wu != nil) {
        if (errOut) *errOut = @"Cannot combine --wait-text and --wait-until";
        return NO;
    }
    if (outText) *outText = wu ?: wt;
    return YES;
}

static NSString *usageText(void) {
    return
    @"safari-ctl: native raw-AppleEvent Safari automation CLI (JSON stdout)\n"
    @"Runs in the background by default; pass --activate (or use focus) to bring Safari to the front.\n"
    @"OS input (click-os, drag, type-os) briefly raises Safari and restores focus/cursor unless --activate is passed (pass --activate for --right menus); hover uses DOM events in background (--activate for OS cursor).\n\n"
    @"Commands:\n"
    @"  safari-ctl tabs [needle] [--tsv] [--urls] [--compact]             (alias: list)\n"
    @"  safari-ctl snapshot <target> [--max-text|--max 4000] [--max-refs 150] [--interactive-only|--interactive] [--selector|--scope CSS] [--main] [--query STR] [--compact] [--diff]\n"
    @"  safari-ctl snapshot-all [needle] [--max-text|--max 2000] [--max-refs 80] [--interactive-only|--interactive] [--compact]\n"
    @"  safari-ctl read <target> [--max 12000] [--selector|--scope CSS] [--main] [--meta] [--find|--grep STR] [--context 2] [--links] [--forms] [--buttons] [--compact]   (alias: text)\n"
    @"  safari-ctl read-all [needle] [--max 4000] [--compact]\n"
    @"  safari-ctl eval <target> <js|@file|-> [--activate] [--timeout SEC]       (alias: js)\n"
    @"  safari-ctl wait <target> [js-expr] [--text STR] [--selector CSS] [--timeout 15] [--interval SEC]\n"
    @"  safari-ctl navigate <target> <url> [--wait] [--wait-expr EXPR] [--wait-text|--wait-until STR] [--wait-selector CSS] [--settle immediate|adaptive] [--timeout 15] [--activate] [--snapshot [--compact] [--diff] [--interactive-only] [--max-text N] [--max-refs N]]  (alias: goto)\n"
    @"  safari-ctl click <target> <@eN|text-regex|css> [--css] [--literal|--text] [--strict] [--heal] [--double] [--allow-submit] [--activate] [--wait-expr EXPR] [--wait-text|--wait-until STR] [--wait-selector CSS] [--settle immediate|adaptive] [--timeout 10] [--snapshot [--compact] [--diff] [--max-text N] [--max-refs N] [--interactive-only]]\n"
    @"  safari-ctl obstacles <target>\n"
    @"  safari-ctl dismiss <target> [--allow-submit] [--activate]\n"
    @"  safari-ctl click-os <target> <@eN|text|css> [--css] [--literal|--text] [--strict] [--double] [--right] [--allow-submit] [--activate]\n"
    @"  safari-ctl hover <target> <@eN|text|css> [--css] [--literal|--text] [--strict] [--activate]\n"
    @"  safari-ctl drag <target> <from> <to> [--css] [--steps 12] [--activate]\n"
    @"  safari-ctl type-os <target> <text> [--selector @eN|css] [--activate]\n"
    @"  safari-ctl fill <target> [<key|@eN|css> <value>] [--json FILE] [--set K=V ...] [--file K=PATH ...] [--check K ...] [--click QUERY [--css] [--allow-submit]] [--settle immediate|adaptive] [--wait-until|--wait-text STR] [--timeout 10] [--snapshot [--compact] [--diff] [--interactive-only] [--max-text N] [--max-refs N]] [--activate]\n"
    @"  safari-ctl select <target> <@eN|key|css> <value-or-label> [--css] [--allow-submit] [--activate]\n"
    @"  safari-ctl press <target> <key> [--selector @eN|CSS] [--meta] [--ctrl] [--alt] [--shift] [--allow-submit] [--activate]\n"
    @"  safari-ctl scroll <target> <up|down|top|bottom|@eN|css:SEL> [--px 600]\n"
    @"  safari-ctl upload <target> <file-path> [--selector @eN|\"input[type=file]\"] [--activate]\n"
    @"  safari-ctl net <target> <start|read|stop|clear> [--max 200] [--capture-bodies] [--filter STR] [--clear]\n"
    @"  safari-ctl wait-download [--dir ~/Downloads] [--since-ms N] [--timeout 30] [--glob \"*.pdf\"]\n"
    @"  safari-ctl batch <target> <json|@file|-> [--allow-submit] [--activate] [--settle immediate|adaptive] [--wait-until|--wait-text STR] [--timeout SEC] [--snapshot [--compact] [--diff] [--interactive-only] [--max-text N] [--max-refs N]]\n"
    @"  safari-ctl parallel <json|@file|-> [--allow-submit] [--timeout SEC]\n"
    @"  safari-ctl fetch <target> <url1> [url2 ...] [--header K:V ...] [--header-eval K=JS ...] [--timeout 20] [--max-body 200000]\n"
    @"  safari-ctl open <url> [--reuse needle] [--activate] [--wait] [--timeout SEC] [--wait-expr EXPR] [--wait-text|--wait-until STR] [--wait-selector CSS] [--settle immediate|adaptive] [--snapshot [--compact] [--interactive-only] [--max-text N] [--max-refs N]]\n"
    @"  safari-ctl focus <target> [--background]\n"
    @"  safari-ctl back <target>\n"
    @"  safari-ctl forward <target>\n"
    @"  safari-ctl reload <target>\n"
    @"  safari-ctl close <target> [--force]\n"
    @"  safari-ctl screenshot <target> <out.png> [--full-page] [--max-pages 12] [--activate]  (painted:false = Safari occluded, pass --activate)\n"
    @"  safari-ctl pipe\n"
    @"  safari-ctl daemon <status|stop|restart>\n"
    @"  safari-ctl --version\n\n"
    @"Options:\n"
    @"  --no-daemon         Bypass warm daemon and run native raw-AE oneshot directly\n"
    @"  --window W --tab T  Alternative to W:T positional target\n\n"
    @"Target: \"active\", \"W:T\" (1-based window:tab), or URL/title substring (flags accepted in any position; use -- to stop flag parsing).\n"
    @"Refs:   Run `snapshot` to assign @e1, @e2, ... (Shadow DOM + same-origin iframe aware), then pass @eN to click/fill/select/press/scroll/upload.";
}

static BOOL fillResultHasUnverified(NSDictionary *r) {
    if (![r isKindOfClass:[NSDictionary class]]) return NO;
    for (NSString *mapKey in @[@"filled", @"checked"]) {
        id m = r[mapKey];
        if ([m isKindOfClass:[NSDictionary class]]) {
            for (id k in (NSDictionary *)m) {
                id entry = ((NSDictionary *)m)[k];
                if ([entry isKindOfClass:[NSDictionary class]] && [entry[@"verified"] isEqual:@NO]) {
                    return YES;
                }
            }
        }
    }
    return NO;
}

static BOOL receiptHasUnverified(NSArray *arr) {
    if (![arr isKindOfClass:[NSArray class]]) return NO;
    for (id item in arr) {
        if ([item isKindOfClass:[NSDictionary class]] && fillResultHasUnverified((NSDictionary *)item)) {
            return YES;
        }
    }
    return NO;
}

static NSString *buildFastInlineReadJS(NSInteger maxChars, NSString *needFullTok) {
    // Zero-injection 1-AE H7-safe inline reader: uses already-loaded v7 runtime (matching gRuntimeBuild) if present,
    // falls back to full runtime whenever any contenteditable, role~="textbox|searchbox|spinbutton", select, iframe,
    // or ShadowRoot exists, otherwise extracts surrogate-safe text with zero 60 KB injection.
    return [NSString stringWithFormat:
        @"(() => {"
        @"const max=%ld;"
        @"if(window.__sctl&&window.__sctl.v===7&&window.__sctl.build===%@&&window.__sctl.read)return window.__sctl.read({max,links:false,forms:false,buttons:false});"
        @"if(document.querySelector('[contenteditable],[role~=\"textbox\" i],[role~=\"searchbox\" i],[role~=\"spinbutton\" i],select,iframe'))return %@;"
        @"if(document.documentElement){const tw=document.createTreeWalker(document.documentElement,1);for(let n=tw.currentNode;n;n=tw.nextNode()){if(n.shadowRoot)return %@;}}"
        @"const fix=(s)=>{let o='',l=0;for(let i=0;i<s.length;i++){const c=s.charCodeAt(i);if(c>=0xD800&&c<=0xDBFF){if(i+1<s.length){const n=s.charCodeAt(i+1);if(n>=0xDC00&&n<=0xDFFF){i++;continue;}}o+=s.slice(l,i)+'\\uFFFD';l=i+1;}else if(c>=0xDC00&&c<=0xDFFF){o+=s.slice(l,i)+'\\uFFFD';l=i+1;}}return l?o+s.slice(l):s;};"
        @"const cut=(s,m)=>{if(m<=0)return '';if(s.length<=m)return fix(s);let e=m;if(e>0){const c=s.charCodeAt(e-1);if(c>=0xD800&&c<=0xDBFF)e--;}return fix(s.slice(0,e));};"
        @"const raw=document.body?(document.body.innerText||''):'';"
        @"const text=raw.replace(/\\n{3,}/g,'\\n\\n').trim();"
        @"return JSON.stringify(Object.assign(Object.create(null),{ok:true,url:location.href,title:fix(document.title||''),readyState:document.readyState,textLength:text.length,text:cut(text,max),truncated:text.length>max}));"
        @"})()",
        (long)maxChars, jsonStringLiteral(gRuntimeBuild), jsonStringLiteral(needFullTok), jsonStringLiteral(needFullTok)];
}

// MARK: - click --snapshot: settle detection + snapshot on the clicked tab

static const double SETTLE_MAX_SEC = 2.0;

// Runs in the same eval as the action: tracks in-flight fetch/XHR, short setTimeout (<=500ms), likely link/form navigation,
// and DOM mutations (attributes snapshot reads) so idle non-navigating actions settle in ~20ms instead of a blind 100ms wait.
static NSString *settleArmJS(void) {
    return @"(()=>{const w=window;"
           @"try{if(w.parent&&w.parent!==w&&w.parent.document){if(w.parent.__sctlAct)w.parent.__sctlAct.inst(w);return;}}catch(x){}"
           @"if(w.__sctlSettle){w.__sctlSettle.armed=false;try{w.__sctlSettle.o.disconnect();}catch(x){}}"
           @"if(!w.__sctlAct){"
           @"const a={internal:false,curC:null,mC:null,mK:0,mcGen:0,wid:0};"
           @"const isPoll=(ch,s,n)=>{if(!ch)return false;const el=n-s.mt;return (el>350&&ch.w>=8)||(el>650&&ch.w>=4);};"
           @"const isNetPoll=(ch,s,n)=>Boolean(ch&&ch.pol&&ch.nt>=3&&isPoll(ch,s,n));"
           @"const bumpNT=(ch)=>{if(ch&&ch.nlw!==ch.w){ch.nlw=ch.w;ch.nt++;}};"
           @"let mcP=null;try{const mc=new w.MessageChannel();mc.port1.onmessage=()=>{if(a.mC&&a.mC._g===a.mcGen){a.mC=null;a.mK=0;}};mcP=mc.port2;}catch(x){}"
           @"const setMC=(c)=>{if(!c)return;const g=++a.mcGen;c._g=g;a.mC=c;a.mK=0;if(mcP)mcP.postMessage(0);"
           @"else Promise.resolve().then(()=>Promise.resolve().then(()=>Promise.resolve().then(()=>{if(a.mC===c&&a.mcGen===g){a.mC=null;a.mK=0;}})));};"
           @"const purgeW=(pfx)=>{const s=w.__sctlSettle;if(!s||!pfx)return;"
           @"s.tids.forEach((v,k)=>{if(k.startsWith(pfx)){s.tids.delete(k);v.p=Math.max(0,v.p-1);}});"
           @"const c=s.wn.get(pfx)||0;if(c>0){s.net=Math.max(0,s.net-c);s.wn.delete(pfx);}s.cw.delete(pfx);};"
           @"a.purgeW=purgeW;"
           @"const bumpMsg=()=>{const s=w.__sctlSettle;if(!s||!s.armed||s.mg)return;const ch=a.curC||a.mC;"
           @"if(isPoll(ch,s,performance.now()))return;s.mg=true;s.quiet=Math.max(s.quiet,100);s.t=performance.now();};"
           @"const trackNet=(p,st,ch,pfx,lp)=>{if(!st||!st.armed)return p;"
           @"const pol=lp!==undefined?lp:isNetPoll(ch,st,performance.now());if(!pol){st.net++;if(pfx)st.wn.set(pfx,(st.wn.get(pfx)||0)+1);}let d=false;"
           @"const dec=()=>{if(d)return;d=true;if(!pol){if(!pfx||st.wn.has(pfx)){st.net=Math.max(0,st.net-1);if(pfx)st.wn.set(pfx,Math.max(0,(st.wn.get(pfx)||0)-1));}"
           @"const n=performance.now();if(!(lp!==undefined?lp:isNetPoll(ch,st,n)))st.t=n;}if(ch)setMC(ch);};"
           @"if(p&&typeof p.then==='function')p.then(dec,dec);else dec();return p;};"
           @"a.inst=(tw)=>{if(!tw||tw.__sctlInst)return;tw.__sctlInst=true;if(!tw.__sctlId)tw.__sctlId=++a.wid;"
           @"const pfx=tw===w?'':(tw.__sctlId+':');const rcv=(t)=>(t==null||t===w)?tw:t;"
           @"if(tw===w){tw.addEventListener('beforeunload',()=>{w.__sctlLeaving=true;});tw.addEventListener('pageshow',(ev)=>{if(ev&&ev.persisted)w.__sctlLeaving=false;});}"
           @"else{tw.addEventListener('pagehide',()=>purgeW(pfx));if(w.__sctlSettle)w.__sctlSettle.cw.set(pfx,tw);}"
           @"tw.addEventListener('click',(ev)=>{const s=w.__sctlSettle;if(!s||!s.armed)return;"
           @"const path=ev.composedPath?ev.composedPath():[ev.target];let lnk=null,btn=null;"
           @"for(let i=0;i<path.length;i++){const el=path[i];if(!el||(!el.localName&&!el.tagName))continue;const g=(el.localName||el.tagName||'').toLowerCase();"
           @"if(!lnk&&(g==='a'||g==='area')&&el.getAttribute&&el.getAttribute('href')){lnk=el;break;}"
           @"if(!btn&&(g==='button'||(g==='input'&&el.type!=='text'&&el.type!=='email'&&el.type!=='password')||(el.getAttribute&&el.getAttribute('role')==='button')))btn=el;}"
           @"if(lnk){const hr=lnk.getAttribute('href')||'';"
           @"Promise.resolve().then(()=>{if(!s.armed)return;if(ev.defaultPrevented)s.quiet=Math.max(s.quiet,100);"
           @"else if(hr&&!hr.startsWith('#')&&!hr.startsWith('javascript:')&&lnk.target!=='_blank'){if(tw===w||lnk.target==='_top'||lnk.target==='_parent')s.nav=true;else s.quiet=Math.max(s.quiet,100);}});}"
           @"else if(btn){const mc0=s.mc;Promise.resolve().then(()=>Promise.resolve().then(()=>Promise.resolve().then(()=>{if(s.armed&&s.o&&s.o.takeRecords&&s.hasMut&&s.hasMut(s.o.takeRecords())&&s.touch)s.touch();if(s.armed&&s.mc===mc0&&s.net===0&&s.tids.size===0)s.quiet=Math.max(s.quiet,100);})));}},true);"
           @"tw.addEventListener('submit',(ev)=>{const s=w.__sctlSettle;if(s&&s.armed)"
           @"Promise.resolve().then(()=>{if(!ev.defaultPrevented&&s.armed){if(tw===w)s.nav=true;else s.quiet=Math.max(s.quiet,100);}});},true);"
           @"const WP=tw.WebSocket&&tw.WebSocket.prototype;if(WP&&typeof WP.send==='function'){const ows=WP.send;try{WP.send=function(){bumpMsg();return ows.apply(this,arguments);};}catch(x){}}"
           @"const KP=tw.Worker&&tw.Worker.prototype;if(KP&&typeof KP.postMessage==='function'){const owp=KP.postMessage;try{KP.postMessage=function(){bumpMsg();return owp.apply(this,arguments);};}catch(x){}}"
           @"const of=tw.fetch;if(typeof of==='function'){try{tw.fetch=function(){"
           @"const s=w.__sctlSettle;if(!s||!s.armed)return of.apply(rcv(this),arguments);"
           @"const ch=a.curC||a.mC;bumpNT(ch);const pol=isNetPoll(ch,s,performance.now());"
           @"if(!pol){s.net++;if(pfx)s.wn.set(pfx,(s.wn.get(pfx)||0)+1);}let d=false;"
           @"const dec=()=>{if(d)return;d=true;if(!pol){if(!pfx||s.wn.has(pfx)){s.net=Math.max(0,s.net-1);if(pfx)s.wn.set(pfx,Math.max(0,(s.wn.get(pfx)||0)-1));}"
           @"const n=performance.now();if(!isNetPoll(ch,s,n))s.t=n;}if(ch)setMC(ch);};"
           @"try{const p=of.apply(rcv(this),arguments);if(p&&typeof p.then==='function')p.then((r)=>{try{if(r&&r.body){r.body.__sctlS=s;r.body.__sctlC=ch;r.body.__sctlP=pfx;r.body.__sctlPol=pol;}}catch(x){}dec();},dec);else dec();return p;}catch(e){dec();throw e;}};}catch(x){}}"
           @"const RP=tw.Response&&tw.Response.prototype;if(RP){const bm=['text','json','arrayBuffer','blob','formData','bytes'];"
           @"for(let i=0;i<bm.length;i++){const m=bm[i],om=RP[m];if(typeof om==='function'){try{RP[m]=function(){"
           @"const s=w.__sctlSettle;if(!s||!s.armed)return om.apply(this,arguments);const b=this&&this.body,ch=(b&&b.__sctlC)||a.curC||a.mC,bp=(b&&b.__sctlP)||pfx,lp=b?b.__sctlPol:undefined;return trackNet(om.apply(this,arguments),s,ch,bp,lp);};}catch(x){}}}"
           @"const ocl=RP.clone;if(typeof ocl==='function'){try{RP.clone=function(){const b0=this&&this.body,st=b0&&b0.__sctlS,ch=b0&&b0.__sctlC,bp=b0&&b0.__sctlP,lp=b0&&b0.__sctlPol;"
           @"const r=ocl.apply(this,arguments);try{if(st){if(this&&this.body){this.body.__sctlS=st;this.body.__sctlC=ch;this.body.__sctlP=bp;this.body.__sctlPol=lp;}"
           @"if(r&&r.body){r.body.__sctlS=st;r.body.__sctlC=ch;r.body.__sctlP=bp;r.body.__sctlPol=lp;}}}catch(x){}return r;};}catch(x){}}}"
           @"const RS=tw.ReadableStream&&tw.ReadableStream.prototype;if(RS){"
           @"if(typeof RS.getReader==='function'){const ogr=RS.getReader;try{RS.getReader=function(){"
           @"const rd=ogr.apply(this,arguments);const st0=this&&this.__sctlS,st=(st0&&st0.armed)?st0:(st0?w.__sctlSettle:null),ch=this&&this.__sctlC,bp=this&&this.__sctlP,lp=this&&this.__sctlPol;"
           @"if(st&&rd&&typeof rd.read==='function'){const ord=rd.read;rd.read=function(){return trackNet(ord.apply(this,arguments),st,ch,bp,lp);};}"
           @"return rd;};}catch(x){}}"
           @"if(typeof RS.pipeThrough==='function'){const opt=RS.pipeThrough;try{RS.pipeThrough=function(){"
           @"const out=opt.apply(this,arguments);try{if(out&&this&&this.__sctlS){out.__sctlS=this.__sctlS;out.__sctlC=this.__sctlC;out.__sctlP=this.__sctlP;out.__sctlPol=this.__sctlPol;}}catch(x){}return out;};}catch(x){}}"
           @"if(typeof RS.pipeTo==='function'){const op2=RS.pipeTo;try{RS.pipeTo=function(){"
           @"const st0=this&&this.__sctlS,st=(st0&&st0.armed)?st0:(st0?w.__sctlSettle:null),ch=this&&this.__sctlC,bp=this&&this.__sctlP,lp=this&&this.__sctlPol;const p=op2.apply(this,arguments);return st?trackNet(p,st,ch,bp,lp):p;};}catch(x){}}"
           @"const wrapIt=(m)=>{const oi=RS[m];if(typeof oi!=='function')return;try{RS[m]=function(){"
           @"const it=oi.apply(this,arguments);const st0=this&&this.__sctlS,st=(st0&&st0.armed)?st0:(st0?w.__sctlSettle:null),ch=this&&this.__sctlC,bp=this&&this.__sctlP,lp=this&&this.__sctlPol;"
           @"if(st&&it&&typeof it.next==='function'){const on=it.next;it.next=function(){return trackNet(on.apply(this,arguments),st,ch,bp,lp);};}"
           @"return it;};}catch(x){}};if(typeof Symbol==='function'&&Symbol.asyncIterator)wrapIt(Symbol.asyncIterator);wrapIt('values');}"
           @"const XP=tw.XMLHttpRequest&&tw.XMLHttpRequest.prototype;if(XP&&typeof XP.send==='function'){const os=XP.send;try{XP.send=function(){"
           @"const s=w.__sctlSettle;if(!s||!s.armed)return os.apply(this,arguments);"
           @"const ch=a.curC||a.mC;bumpNT(ch);const pol=isNetPoll(ch,s,performance.now());"
           @"if(!pol){s.net++;if(pfx)s.wn.set(pfx,(s.wn.get(pfx)||0)+1);}let d=false;"
           @"const dec=()=>{if(d)return;d=true;if(!pol){if(!pfx||s.wn.has(pfx)){s.net=Math.max(0,s.net-1);if(pfx)s.wn.set(pfx,Math.max(0,(s.wn.get(pfx)||0)-1));}"
           @"const n=performance.now();if(!isNetPoll(ch,s,n))s.t=n;}};"
           @"try{this.addEventListener('loadend',dec,{once:true});}catch(x){}try{return os.apply(this,arguments);}catch(e){dec();throw e;}};}catch(x){}}"
           @"const ost=tw.setTimeout,oct=tw.clearTimeout,oci=tw.clearInterval;if(typeof ost==='function'&&typeof oct==='function'){try{"
           @"tw.setTimeout=function(fn,dl){const s=w.__sctlSettle;const ms=Math.max(0,Number(dl)||0);"
           @"if((tw===w&&a.internal)||!s||!s.armed||typeof fn!=='function'||ms>500)return ost.apply(rcv(this),arguments);"
           @"const fnS=String(fn).slice(0,120),isNat=fnS.indexOf('[native code]')>=0,cur=a.curC||a.mC;"
           @"let ch=null;"
           @"if(cur&&(cur.fn===fn||(!isNat&&cur.fnS===fnS)))ch=cur;"
           @"else if(!a.curC&&a.mC&&a.mC.nat&&isNat&&a.mK===0){ch=a.mC;a.mK=1;}"
           @"else if(!cur){const fc=s.fnC.get(fn);if(fc&&fc.p===0)ch=fc;}"
           @"const ex=[];for(let i=2;i<arguments.length;i++)ex.push(arguments[i]);"
           @"const pCh=ch||(cur&&cur.pol?cur:null);"
           @"if(isPoll(pCh,s,performance.now())){s.scan(document);if(isPoll(pCh,s,performance.now())){"
           @"const passC=pCh,mp=Boolean(ch);return ost.call(rcv(this),()=>{if(mp)passC.pol=true;const n0=performance.now();if(n0-passC.lf>=20){passC.w++;passC.lf=n0;}"
           @"const pc=a.curC;a.curC=passC;try{return fn.apply(tw,ex);}finally{a.curC=pc;setMC(passC);}},dl);}}"
           @"if(!ch){ch={id:++s.cid,fn:fn,fnS:fnS,nat:isNat,w:0,lf:0,p:0,nt:0,nlw:-1,pol:false};s.cc.add(ch);if(!isNat)s.fnC.set(fn,ch);}else s.cc.add(ch);"
           @"let tid=0,tk='';ch.p++;const wr=()=>{s.tids.delete(tk);ch.p=Math.max(0,ch.p-1);const n0=performance.now();if(n0-ch.lf>=20){ch.w++;ch.lf=n0;}"
           @"const pc=a.curC;a.curC=ch;try{return fn.apply(tw,ex);}finally{a.curC=pc;setMC(ch);const n1=performance.now();if(!isPoll(ch,s,n1))s.t=n1;}};"
           @"tid=ost.call(rcv(this),wr,dl);tk=pfx+tid;s.tids.set(tk,ch);return tid;};"
           @"const clr=(orig)=>function(id){const s=w.__sctlSettle;if(s){const tk=pfx+id,c=s.tids.get(tk);if(c){s.tids.delete(tk);c.p=Math.max(0,c.p-1);s.t=performance.now();}}return orig.apply(rcv(this),arguments);};"
           @"tw.clearTimeout=clr(oct);if(typeof oci==='function')tw.clearInterval=clr(oci);}catch(x){}}};"
           @"a.inst(w);w.__sctlAct=a;}"
           @"w.__sctlLeaving=false;"
           @"const now0=performance.now(),s={h:location.href,t:now0,mt:now0,mc:0,quiet:20,cid:0,armed:true,nav:false,fresh:false,mg:false,net:0,tids:new Map(),wn:new Map(),cw:new Map(),cc:new Set(),fnC:new WeakMap()};"
           @"const seen=new WeakSet(),touch=()=>{const n=performance.now();s.t=n;s.mt=n;s.mc++;s.cc.forEach((c)=>{c.w=0;c.lf=0;c.nt=0;c.nlw=-1;c.pol=false;});};"
           @"const hasMut=(rs)=>{if(!rs||!rs.length)return false;const aF=new Map(),cF=new Map();for(let i=0;i<rs.length;i++){const r=rs[i];if(r.type==='childList')return true;if(r.type==='attributes'){let m=aF.get(r.target);if(!m){m=new Map();aF.set(r.target,m);}if(!m.has(r.attributeName))m.set(r.attributeName,r.oldValue);}else if(r.type==='characterData'){if(!cF.has(r.target))cF.set(r.target,r.oldValue);}}let chg=false;aF.forEach((m,el)=>{if(chg)return;m.forEach((ov,at)=>{if(!chg&&(!el||!el.getAttribute||el.getAttribute(at)!==ov))chg=true;});});if(chg)return true;cF.forEach((ov,nd)=>{if(!chg&&(!nd||nd.nodeValue!==ov))chg=true;});return chg;};"
           @"s.touch=touch;s.hasMut=hasMut;s.o=new MutationObserver((rs)=>{if(hasMut(rs))touch();});"
           @"s.scan=(r)=>{if(!r)return;if(!seen.has(r)){seen.add(r);touch();try{s.o.observe(r,{subtree:true,childList:true,characterData:true,characterDataOldValue:true,attributes:true,attributeOldValue:true,"
           @"attributeFilter:['class','hidden','disabled','open','role','href','src','value','type','required','placeholder','title','alt','label','contenteditable',"
           @"'aria-label','aria-labelledby','aria-hidden','aria-expanded','aria-busy','aria-disabled','aria-required','aria-checked','aria-selected','checked','selected','id','name','for','autocomplete']});}catch(x){}}"
           @"if(r.readyState&&r.readyState!=='complete')touch();"
           @"const all=r.querySelectorAll?r.querySelectorAll('*'):[];for(let i=0;i<all.length;i++){const e=all[i];let c=e.shadowRoot;"
           @"if(e.localName==='iframe'){try{c=e.contentDocument;if(c&&e.contentWindow){w.__sctlAct.inst(e.contentWindow);if(e.contentWindow.__sctlId)s.cw.set(e.contentWindow.__sctlId+':',e.contentWindow);}}catch(x){}}if(c)s.scan(c);}"
           @"if(r===document){s.cw.forEach((cw,kp)=>{let gone=false;try{gone=cw.closed||!cw.parent||cw.parent===cw;}catch(x){gone=true;}if(gone)w.__sctlAct.purgeW(kp);});}};"
           @"w.__sctlSettle=s;s.scan(document);w.__sctlAct.internal=true;setTimeout(()=>{s.armed=false;try{s.o.disconnect();}catch(x){}},30000);w.__sctlAct.internal=false;})();";
}

// G8 + C7: Reuse active settle tracking within the same document without dropping pending timers/fetches,
// while refreshing s.t/s.mt for the new mutating step so it gets a full quiet window.
static NSString *settleEnsureArmJS(void) {
    return [NSString stringWithFormat:
            @"(()=>{if(!window.__sctlSettle||!window.__sctlSettle.armed){%@}"
            @"else{const _n=performance.now();window.__sctlSettle.t=_n;window.__sctlSettle.mt=_n;}})();",
            settleArmJS()];
}

static NSString *pickCoalescedExpectedUrl(NSString *obsUrl, NSString *resolvedUrl) {
    // C1/C2/G3: Prefer fresh non-blank obsUrl (avoids stale cached URL on title-matched tabs), falling back to resolvedUrl when obsUrl is provisional about:blank.
    if (obsUrl.length > 0 && !isBlankBrowserUrl(obsUrl)) return obsUrl;
    return resolvedUrl.length > 0 ? resolvedUrl : obsUrl;
}

static BOOL batchNetStepIsReadOnly(NSDictionary *st) {
    NSString *act = [st[@"action"] isKindOfClass:[NSString class]] ? st[@"action"] : @"read";
    return [act isEqualToString:@"read"] && !isStrictJsonTrue(st[@"clear"]);
}

static BOOL batchStepIsReadOnly(NSDictionary *st) {
    NSString *op = [st[@"op"] isKindOfClass:[NSString class]] ? st[@"op"] : @"";
    if ([op isEqualToString:@"net"]) return batchNetStepIsReadOnly(st);
    return [op isEqualToString:@"read"] || [op isEqualToString:@"snapshot"] ||
           [op isEqualToString:@"sleep"] || [op isEqualToString:@"wait"];
}

// Pure tab-shift detector shared by parallel settle/snapshot verification (unit-tested with synthetic tab lists).
static BOOL tabSnapshotShowsShift(
    int rw, int rt, NSString *lastUrl, NSString *needle, NSString *matchType,
    NSArray<NSArray<NSString *> *> *origUrls,
    NSArray<NSArray<NSString *> *> *curUrls,
    NSArray<NSArray<NSString *> *> *curNames,
    NSString **outNewUrl
) {
    if (!curUrls || rw < 1 || (NSUInteger)rw > curUrls.count) return YES;
    NSArray<NSString *> *wu = curUrls[(NSUInteger)(rw - 1)];
    if (rt < 1 || (NSUInteger)rt > wu.count) return YES;
    NSString *curUrl = wu[(NSUInteger)(rt - 1)] ?: @"";
    // G1: Tab close always shifts; tab insert shifts only if target URL changed (catches [A,B]->[A,X,C], allows [A,B]->[A,B,C] where B opened C without navigating).
    if (origUrls && (NSUInteger)(rw - 1) < origUrls.count) {
        NSUInteger origCount = origUrls[(NSUInteger)(rw - 1)].count;
        if (wu.count < origCount) return YES;
        if (wu.count > origCount && (lastUrl.length == 0 || ![curUrl isEqualToString:lastUrl])) return YES;
    }
    // C7/G2: If the tab's last known URL now appears at other indices more often than originally,
    // a tab was inserted, moved, or swapped into (rw, rt) - reject as TAB_SHIFTED for ALL target types.
    if (lastUrl.length > 0) {
        NSUInteger origOther = 0, curOther = 0;
        if (origUrls) {
            for (NSUInteger wi = 0; wi < origUrls.count; wi++) {
                NSArray<NSString *> *wArr = origUrls[wi];
                for (NSUInteger ti = 0; ti < wArr.count; ti++) {
                    if ((int)wi + 1 == rw && (int)ti + 1 == rt) continue;
                    if ([wArr[ti] isEqualToString:lastUrl]) origOther++;
                }
            }
        }
        for (NSUInteger wi = 0; wi < curUrls.count; wi++) {
            NSArray<NSString *> *wArr = curUrls[wi];
            for (NSUInteger ti = 0; ti < wArr.count; ti++) {
                if ((int)wi + 1 == rw && (int)ti + 1 == rt) continue;
                if ([wArr[ti] isEqualToString:lastUrl]) curOther++;
            }
        }
        if (curOther > origOther) return YES;
    }
    if (needle.length > 0) {
        BOOL wantN = [matchType isEqualToString:@"title"];
        for (NSUInteger wi = 0; wi < curUrls.count; wi++) {
            NSArray<NSString *> *wArr = curUrls[wi];
            NSArray<NSString *> *nArr = (curNames && wi < curNames.count) ? curNames[wi] : nil;
            for (NSUInteger ti = 0; ti < wArr.count; ti++) {
                if ((int)wi + 1 == rw && (int)ti + 1 == rt) continue;
                NSString *u = wArr[ti] ?: @"";
                NSString *nm = (nArr && ti < nArr.count) ? (nArr[ti] ?: @"") : @"";
                BOOL hit = wantN ? [nm.lowercaseString containsString:needle] : [u.lowercaseString containsString:needle];
                if (hit) return YES; // Original search target moved to another index!
            }
        }
    }
    if (outNewUrl) *outNewUrl = wu[(NSUInteger)(rt - 1)] ?: @"";
    return NO;
}

// Adaptive settle: ~20ms quiet for idle non-navigating DOM actions, ~100ms for SPA prevented links/URL shifts,
// waits for active fetch/body/stream/XHR and <=500ms timers, and ~250ms for cross-doc navigation or fresh documents.
static NSString *settleExprJS(void) {
    return [NSString stringWithFormat:
           @"(()=>{const w=window;if(w.__sctlLeaving||document.readyState!=='complete')return false;"
           @"const s=w.__sctlSettle,n=performance.now();if(!s||!s.armed){%@if(w.__sctlSettle)w.__sctlSettle.fresh=true;return false;}"
           @"if(s.h!==location.href){s.h=location.href;s.t=n;s.quiet=Math.max(s.quiet||20,100);}"
           @"s.scan(document);"
           @"if(s.net>0||(s.tids&&s.tids.size>0))return false;"
           @"const q=Math.max(s.quiet||20,(s.nav||s.fresh)?250:20);"
           @"if(n-s.t<q)return false;"
           @"const ok=performance.now()-s.t>=q;if(ok){s.armed=false;try{s.o.disconnect();}catch(x){}}return ok;})()", settleArmJS()];
}

static NSString *snapshotCallJS(NSDictionary *vals, NSSet *bools) {
    NSString *maxStr = vals[@"--max-text"] ?: vals[@"--max"];
    NSInteger maxText = maxStr ? [maxStr integerValue] : 4000;
    NSInteger maxRefs = vals[@"--max-refs"] ? [vals[@"--max-refs"] integerValue] : 150;
    BOOL interactiveOnly = [bools containsObject:@"--interactive-only"] || [bools containsObject:@"--interactive"];
    BOOL diff = [bools containsObject:@"--diff"];
    BOOL compact = [bools containsObject:@"--compact"];
    NSMutableDictionary *opts = [@{@"maxText": @(maxText), @"maxRefs": @(maxRefs), @"interactiveOnly": @(interactiveOnly), @"diff": @(diff), @"compact": @(compact)} mutableCopy];
    NSString *sel = vals[@"--selector"] ?: vals[@"--scope"];
    if (sel.length > 0) opts[@"selector"] = sel;
    if ([bools containsObject:@"--main"]) opts[@"main"] = @YES;
    NSString *q = vals[@"--query"];
    if (q.length > 0) opts[@"query"] = q;
    return [NSString stringWithFormat:@"window.__sctl.snapshot(%@)", jsonEncode(opts, NO)];
}

static NSString *buildSnapCallJSFromDict(NSDictionary *t, BOOL forSnapshotOp) {
    NSMutableDictionary *sv = [NSMutableDictionary dictionary];
    NSMutableSet *sb = [NSMutableSet set];
    if (t[@"maxText"]) sv[@"--max-text"] = [NSString stringWithFormat:@"%@", t[@"maxText"]];
    else if (t[@"max"]) sv[@"--max"] = [NSString stringWithFormat:@"%@", t[@"max"]];
    if (t[@"maxRefs"]) sv[@"--max-refs"] = [NSString stringWithFormat:@"%@", t[@"maxRefs"]];
    if (isStrictJsonTrue(t[@"interactiveOnly"]) || isStrictJsonTrue(t[@"interactive"])) [sb addObject:@"--interactive-only"];
    if (isStrictJsonTrue(t[@"diff"])) [sb addObject:@"--diff"];
    if (isStrictJsonTrue(t[@"compact"])) [sb addObject:@"--compact"];
    id rawSel = forSnapshotOp ? (t[@"selector"] ?: t[@"scope"]) : (t[@"snapshotSelector"] ?: t[@"snapshotScope"]);
    if ([rawSel isKindOfClass:[NSString class]] && ((NSString *)rawSel).length > 0) sv[@"--selector"] = (NSString *)rawSel;
    if (forSnapshotOp ? isStrictJsonTrue(t[@"main"]) : isStrictJsonTrue(t[@"snapshotMain"])) [sb addObject:@"--main"];
    id rawQ = forSnapshotOp ? t[@"query"] : t[@"snapshotQuery"];
    if ([rawQ isKindOfClass:[NSString class]] && ((NSString *)rawQ).length > 0) sv[@"--query"] = (NSString *)rawQ;
    return snapshotCallJS(sv, sb);
}

static BOOL readDictNeedsRuntime(NSDictionary *s) {
    if (isStrictJsonTrue(s[@"links"]) || isStrictJsonTrue(s[@"forms"]) || isStrictJsonTrue(s[@"buttons"]) ||
        isStrictJsonTrue(s[@"main"]) || isStrictJsonTrue(s[@"compact"]) || isStrictJsonTrue(s[@"meta"])) return YES;
    id sel = s[@"selector"] ?: s[@"scope"];
    if ([sel isKindOfClass:[NSString class]] && ((NSString *)sel).length > 0) return YES;
    id find = s[@"find"] ?: s[@"grep"];
    if ([find isKindOfClass:[NSString class]] && ((NSString *)find).length > 0) return YES;
    return NO;
}

static NSString *buildReadCallJSFromDict(NSDictionary *s, NSInteger maxC) {
    NSMutableDictionary *opts = [@{
        @"max": @(maxC),
        @"links": @(isStrictJsonTrue(s[@"links"])),
        @"forms": @(isStrictJsonTrue(s[@"forms"])),
        @"buttons": @(isStrictJsonTrue(s[@"buttons"])),
    } mutableCopy];
    id sel = s[@"selector"] ?: s[@"scope"];
    if ([sel isKindOfClass:[NSString class]] && ((NSString *)sel).length > 0) opts[@"selector"] = (NSString *)sel;
    if (isStrictJsonTrue(s[@"main"])) opts[@"main"] = @YES;
    if (isStrictJsonTrue(s[@"meta"])) opts[@"meta"] = @YES;
    id find = s[@"find"] ?: s[@"grep"];
    if ([find isKindOfClass:[NSString class]] && ((NSString *)find).length > 0) {
        opts[@"find"] = (NSString *)find;
        NSInteger ctxL = isStrictJsonNumber(s[@"context"]) ? [(NSNumber *)s[@"context"] integerValue] : 2;
        if (ctxL < 0) ctxL = 0;
        if (ctxL > 20) ctxL = 20;
        opts[@"context"] = @(ctxL);
    }
    if (isStrictJsonTrue(s[@"compact"])) opts[@"compact"] = @YES;
    return [NSString stringWithFormat:@"window.__sctl.read(%@)", jsonEncode(opts, NO)];
}

// Wait for a Safari tab to report visibilityState === 'visible' and complete 2 rAF ticks.
// Returns 1 if painted, 0 if hidden/occluded/timed out, -1 on AppleEvent error (sets *errOut / *errCodeOut).
// When waitOnHidden is NO (active single-frame shot without tab switch), returns 0 immediately on 'hidden'
// instead of holding osInputLock for 500ms while Safari is occluded.
static int waitForTabPaint(int w, int t, BOOL waitOnHidden, double maxSec, NSString **errOut, int *errCodeOut) {
    NSString *paintTok = uniqueSentinel(@"SHOT_PAINT");
    NSString *armJs = [NSString stringWithFormat:
        @"(() => { if (document.visibilityState !== 'visible') return 'hidden'; "
        @"const k = %@; if (!window[k]) { window[k] = 'pending'; "
        @"requestAnimationFrame(() => requestAnimationFrame(() => { if (window[k] === 'pending') window[k] = 'painted'; })); } "
        @"return window[k]; })()", jsonStringLiteral(paintTok)];
    int result = 0;
    BOOL armed = NO;
    double paintDl = nowMono() + (maxSec > 0 ? maxSec : 0.5);
    while (1) {
        double rem = paintDl - nowMono();
        if (rem <= 0) break;
        NSString *pErr = nil; int pCode = 0;
        NSString *st = aeRunJSOnTabSync(w, t, armJs, NO, MIN(0.5, MAX(0.05, rem)), &pErr, &pCode);
        if (!st) {
            if (errOut) *errOut = pErr ?: @"Failed to check Safari tab paint state.";
            if (errCodeOut) *errCodeOut = pCode > 0 ? pCode : 2;
            result = -1;
            break;
        }
        if ([st isEqualToString:@"painted"]) { armed = YES; result = 1; break; }
        if ([st isEqualToString:@"hidden"] && !waitOnHidden) break;
        if ([st isEqualToString:@"pending"]) armed = YES;
        double left = paintDl - nowMono();
        if (left <= 0) break;
        usleep((useconds_t)(MIN(0.020, left) * 1e6));
    }
    if (armed) {
        (void)aeRunJSOnTabSync(w, t, [NSString stringWithFormat:@"delete window[%@];'ok'", jsonStringLiteral(paintTok)], NO, 0.5, nil, nil);
    }
    return result;
}

typedef int (^BgShotGetCurTabBlock)(void);
typedef BOOL (^BgShotSelectTabBlock)(int tabIdx, NSString **errOut);
typedef int (^BgShotWaitPaintBlock)(BOOL switchedTab, NSString **errOut, int *errCodeOut);
typedef BOOL (^BgShotCaptureBlock)(BOOL painted, NSString **errOut, int *errCodeOut);

// Shared background screenshot tab-switch + paint-verify + guaranteed-restore transaction (also tested via _test-bg-screenshot-tx).
static BOOL bgScreenshotTabTransaction(
    int targetTab,
    BOOL fullPage,
    BgShotGetCurTabBlock getCurTab,
    BgShotSelectTabBlock selectTab,
    BgShotWaitPaintBlock waitPaint,
    BgShotCaptureBlock capture,
    NSString **errOut,
    int *errCodeOut
) {
    int prevTab = -1;
    __block BOOL switchedTab = NO;
    if (targetTab > 0) {
        prevTab = getCurTab();
        if (prevTab <= 0) {
            if (errOut) *errOut = @"Could not determine current Safari tab for window; refusing to switch tab for background screenshot.";
            if (errCodeOut) *errCodeOut = 2;
            return NO;
        }
        if (prevTab != targetTab) {
            NSString *selErr = nil;
            if (!selectTab(targetTab, &selErr)) {
                // Uncertain select failure (e.g. AE timeout after Safari applied the switch): check and restore prevTab.
                // If getCurTab() also fails (curAfter <= 0), still attempt to restore prevTab defensively.
                int curAfter = getCurTab();
                NSString *msg = selErr ?: @"Failed to select Safari tab for screenshot";
                if (curAfter <= 0 || curAfter != prevTab) {
                    NSString *rErr = nil;
                    if (!selectTab(prevTab, &rErr)) {
                        msg = [NSString stringWithFormat:@"%@; also failed to restore previous tab: %@", msg, rErr ?: @"unknown error"];
                    }
                }
                if (errOut) *errOut = msg;
                if (errCodeOut) *errCodeOut = 2;
                return NO;
            }
            switchedTab = YES;
        }
    }

    BOOL (^restoreTab)(NSString **) = ^BOOL(NSString **rErrOut) {
        if (!switchedTab || prevTab <= 0) return YES;
        switchedTab = NO;
        return selectTab(prevTab, rErrOut);
    };
    NSString *(^combineRestoreErr)(NSString *) = ^NSString *(NSString *msg) {
        NSString *rErr = nil;
        if (!restoreTab(&rErr)) {
            return [NSString stringWithFormat:@"%@; also failed to restore previous tab: %@", msg ?: @"Screenshot failed", rErr ?: @"unknown error"];
        }
        return msg;
    };

    NSString *pErr = nil; int pCode = 0;
    int paintState = waitPaint(switchedTab, &pErr, &pCode);
    if (paintState < 0) {
        if (switchedTab || fullPage) {
            NSString *msg = combineRestoreErr(pErr ?: @"Failed to verify Safari tab paint state");
            if (errOut) *errOut = msg;
            if (errCodeOut) *errCodeOut = pCode > 0 ? pCode : 2;
            return NO;
        }
        paintState = 0; // Single-frame active-tab screenshot still works on non-scriptable pages (e.g. Start Page/PDF)
    } else if (paintState == 0 && (switchedTab || fullPage)) {
        NSString *msg = combineRestoreErr(@"Background Safari tab did not paint (window is likely occluded or hidden). Pass --activate to bring Safari forward.");
        if (errOut) *errOut = msg;
        if (errCodeOut) *errCodeOut = 2;
        return NO;
    }
    BOOL painted = (paintState == 1);

    NSString *capErr = nil; int capCode = 0;
    BOOL capOk = capture(painted, &capErr, &capCode);
    if (!capOk) {
        NSString *msg = combineRestoreErr(capErr ?: @"Screenshot capture failed");
        if (errOut) *errOut = msg;
        if (errCodeOut) *errCodeOut = capCode > 0 ? capCode : 3;
        return NO;
    }
    NSString *restoreErr = nil;
    if (!restoreTab(&restoreErr)) {
        if (errOut) *errOut = restoreErr ?: @"Failed to restore previous Safari tab after screenshot";
        if (errCodeOut) *errCodeOut = 3;
        return NO;
    }
    return YES;
}

static CmdResult *dispatchCommand(NSArray<NSString *> *args, NSString *cwd, NSString *stdinData, BOOL isDaemonMode) {
    if (args.count == 1 && [args[0] isEqualToString:@"_test-settle-js"]) {
        return [CmdResult ok:jsonEncode(@{@"arm": settleArmJS(), @"expr": settleExprJS()}, YES)];
    }
    if (args.count == 0) return [CmdResult ok:usageText()];
    NSString *cmd = args[0];
    if ([cmd isEqualToString:@"help"]) return [CmdResult ok:usageText()];
    for (NSString *a in args) {
        if ([a isEqualToString:@"--"]) break;
        if ([a isEqualToString:@"-h"] || [a isEqualToString:@"--help"]) return [CmdResult ok:usageText()];
    }
    if ([cmd isEqualToString:@"--version"] || [cmd isEqualToString:@"-v"] || [cmd isEqualToString:@"version"]) {
        if (args.count > 1) {
            return [CmdResult fail:[NSString stringWithFormat:@"Unknown argument: %@", args[1]] code:1];
        }
        return [CmdResult ok:jsonEncode(@{
            @"ok": @YES,
            @"tool": @"safari-ctl",
            @"version": @MAC_USE_VERSION,
            @"daemonStamp": gVersionStamp ?: @"",
            @"backend": @"native-ae",
            @"runtimeBuild": gRuntimeBuild ?: @"",
        }, YES)];
    }
    // Ergonomic command aliases seen in real agent sessions
    if ([cmd isEqualToString:@"list"]) cmd = @"tabs";
    else if ([cmd isEqualToString:@"text"]) cmd = @"read";
    else if ([cmd isEqualToString:@"goto"]) cmd = @"navigate";
    else if ([cmd isEqualToString:@"js"]) cmd = @"eval";

    if ([cmd isEqualToString:@"daemon"]) {
        if (args.count > 2) {
            return [CmdResult fail:[NSString stringWithFormat:@"Unknown flag or extra argument for daemon: %@", args[2]] code:1];
        }
        NSString *action = args.count >= 2 ? args[1] : @"status";
        if ([action isEqualToString:@"status"]) {
            [gStateLock lock];
            double lastAct = gLastActivity;
            NSUInteger tabCacheSz = gTabCache.count;
            NSUInteger rtLoadedSz = gRuntimeLoadedTabs.count;
            [gStateLock unlock];
            NSDictionary *resp = @{
                @"ok": @YES,
                @"running": @(isDaemonMode),
                @"pid": @(getpid()),
                @"backend": @"native-ae",
                @"requests": @(atomic_load(&gRequests)),
                @"tabCacheHits": @(atomic_load(&gTabCacheHits)),
                @"tabCacheMisses": @(atomic_load(&gTabCacheMisses)),
                @"tabCacheSize": @(tabCacheSz),
                @"runtimeLoadedTabsSize": @(rtLoadedSz),
                @"rssKb": @(daemonRssKb()),
                @"openFds": @(daemonOpenFdCount()),
                @"runtimeHits": @(atomic_load(&gRuntimeHits)),
                @"runtimeInits": @(atomic_load(&gRuntimeInits)),
                @"uptimeSec": @((long)llround(nowMono() - gStartedAt)),
                @"idleSec": @((long)llround(nowMono() - lastAct)),
                @"version": gVersionStamp ?: @"",
                @"runtime": gRuntimePath ?: @"",
                @"socket": gSocketPath ?: @"",
            };
            return [CmdResult ok:jsonEncode(resp, YES)];
        }
        if ([action isEqualToString:@"stop"]) {
            signalDaemonStop();
            return [CmdResult ok:jsonEncode(@{@"ok": @YES, @"stopped": @YES}, YES)];
        }
        return [CmdResult fail:@"Usage: safari-ctl daemon <status|stop|restart>" code:1];
    }

    // Internal deterministic navigation/wait state-machine test hook (used by test_all.py without touching Safari)
    if ([cmd isEqualToString:@"_test-wait-nav"]) {
        NSMutableArray<NSString *> *failures = [NSMutableArray array];
        // 0. "missing value" must read as an empty URL, or waits on blank tabs never finish
        DescType missing = AE_MISSING_VALUE;
        AEDesc missingDesc;
        if (AECreateDesc(typeType, &missing, sizeof(missing), &missingDesc) == noErr) {
            if (aeDescToString(&missingDesc).length != 0) [failures addObject:@"missing value not read as empty"];
            AEDisposeDesc(&missingDesc);
        } else {
            [failures addObject:@"missing value descriptor not created"];
        }
        // 1. Bare-host canonicalization & pending-nav matching
        if (![canonicalizeBrowserUrl(@"https://example.com") isEqualToString:@"https://example.com/"]) {
            [failures addObject:@"canonicalize bare host failed"];
        }
        if (![canonicalizeBrowserUrl(@"https://example.com?a=1") isEqualToString:@"https://example.com/?a=1"]) {
            [failures addObject:@"canonicalize bare host+query failed"];
        }
        if (![canonicalizeBrowserUrl(@"https://example.com/a/b") isEqualToString:@"https://example.com/a/b"]) {
            [failures addObject:@"canonicalize path url mutated"];
        }
        if (!safariPendingNavMatches(@"https://example.com/", @"https://example.com", @"example.com")) {
            [failures addObject:@"pendingNavMatches canonical slash failed"];
        }
        if (safariPendingNavMatches(@"about:blank", @"https://example.com", @"example.com")) {
            [failures addObject:@"pendingNavMatches accepted about:blank"];
        }
        if (safariPendingNavMatches(@"https://other.com", @"https://example.com", @"example.com")) {
            [failures addObject:@"pendingNavMatches accepted other host"];
        }
        // C9 + G3: classifyDocIdProbeReply unit checks
        if (classifyDocIdProbeReply(noErr, NO, 0, @"NODOC_1", @"DOC_A", @"NODOC_1")) [failures addObject:@"probe noneTok should be NO"];
        if (classifyDocIdProbeReply(noErr, NO, 0, @"DOC_B", @"DOC_A", @"NODOC_1")) [failures addObject:@"probe other docId should be NO"];
        if (!classifyDocIdProbeReply(noErr, NO, 0, @"DOC_A", @"DOC_A", @"NODOC_1")) [failures addObject:@"probe matching docId should be YES"];
        if (!classifyDocIdProbeReply(noErr, NO, 0, @"", @"DOC_A", @"NODOC_1")) [failures addObject:@"probe empty reply should fail closed"];
        if (!classifyDocIdProbeReply(errAETimeout, NO, 0, @"", @"DOC_A", @"NODOC_1")) [failures addObject:@"probe send timeout should fail closed"];
        if (!classifyDocIdProbeReply(noErr, YES, errAETimeout, @"", @"DOC_A", @"NODOC_1")) [failures addObject:@"probe reply timeout should fail closed"];
        if (!classifyDocIdProbeReply(noErr, YES, errAENoSuchObject, @"", @"DOC_A", @"NODOC_1")) [failures addObject:@"probe -1728 should fail closed"];
        if (!classifyDocIdProbeReply(noErr, YES, errAEIllegalIndex, @"", @"DOC_A", @"NODOC_1")) [failures addObject:@"probe -1719 should fail closed"];
        if (classifyDocIdProbeReply(noErr, YES, errAEEventNotHandled, @"", @"DOC_A", @"NODOC_1")) [failures addObject:@"probe -1708 Start Page should be NO"];
        // C12/G14 + C1/C2/C4/G3/G5: needle-only verifyExpr with non-blank expectedUrl must still emit NAV_PENDING,
        // and pickCoalescedExpectedUrl falls back to resolvedUrl on provisional about:blank while preferring fresh non-blank obsUrl.
        NSString *ndlOnlyVer = buildTabVerifyExpr(@"example.com", @"url", nil, NO);
        NSString *ndlWrapJs = buildWaitWrappedJS(ndlOnlyVer, @"https://example.com/app", NO, @"MISS_T", @"PEND_T", @"true");
        if (![ndlWrapJs containsString:@"PEND_T"]) [failures addObject:@"needle-only verify with expectedUrl dropped pending token"];
        NSString *coalEffBlank = pickCoalescedExpectedUrl(@"about:blank", @"https://example.com/loading");
        NSString *coalWrapJs = buildWaitWrappedJS(buildTabVerifyExpr(@"example.com", @"url", nil, NO), coalEffBlank, NO, @"MISS_T", @"PEND_T", @"true");
        if (![coalWrapJs containsString:@"PEND_T"]) [failures addObject:@"coalesced about:blank receipt with resolved needle URL dropped pending token"];
        if (![pickCoalescedExpectedUrl(@"https://example.com/fresh", @"https://example.com/stale") isEqualToString:@"https://example.com/fresh"]) {
            [failures addObject:@"pickCoalescedExpectedUrl did not prefer fresh non-blank obsUrl"];
        }

        // Helper to simulate waitExprCore against scripted (locationHref, pURL, exprTruthy) frames.
        NSDictionary *(^simWait)(NSString *, NSString *, NSString *, NSArray<NSDictionary *> *, NSString **, NSString **) =
        ^NSDictionary *(NSString *needle, NSString *expUrl, NSString *mType, NSArray<NSDictionary *> *frames, NSString **outVer, NSString **outUrl) {
            NSString *initVer = (needle.length > 0) ? buildTabVerifyExpr(needle, mType ?: @"url", expUrl, YES) : nil;
            __block NSUInteger idx = 0;
            return waitExprCore(
                initVer, expUrl, needle, mType ?: @"url", @"expr", nowMono() + 2.0, 0.002,
                ^NSString *(NSString *js, double timeoutSec, NSString *missTok, NSString *pendingTok, NSString *curVerify) {
                    (void)js; (void)timeoutSec;
                    NSDictionary *f = frames[MIN(idx, frames.count - 1)];
                    if (idx + 1 < frames.count) idx++;
                    NSString *loc = f[@"loc"] ?: @"";
                    BOOL isBlankLoc = [loc isEqualToString:@"about:blank"] || loc.length == 0;
                    if (curVerify.length > 0) {
                        NSString *canonExp = canonicalizeBrowserUrl(f[@"expectedOverride"] ?: @"");
                        (void)canonExp;
                        // Evaluate whether curVerify accepts loc (supports needle + exact/canonical URL).
                        BOOL needleOk = (needle.length == 0) || [loc.lowercaseString containsString:needle];
                        NSString *quotedLoc = jsonStringLiteral(loc);
                        BOOL urlOk = [curVerify containsString:quotedLoc];
                        if (!(needleOk && urlOk)) {
                            return isBlankLoc ? pendingTok : missTok;
                        }
                    } else if ([js containsString:pendingTok] && isBlankLoc) {
                        return pendingTok;
                    }
                    return [f[@"truthy"] boolValue] ? @"{\"truthy\":true,\"value\":\"ok\"}" : @"{\"truthy\":false,\"value\":false}";
                },
                ^NSString *(double timeoutSec) {
                    (void)timeoutSec;
                    NSUInteger cur = idx > 0 ? idx - 1 : 0;
                    return frames[MIN(cur, frames.count - 1)][@"purl"] ?: @"";
                },
                outVer, outUrl
            );
        };

        // Case A: about:blank x2 -> committed URL (false -> true)
        NSDictionary *rA = simWait(@"ashbyhq.com/linear", @"https://jobs.ashbyhq.com/linear/123/application", @"url", @[
            @{@"loc": @"about:blank", @"purl": @"https://jobs.ashbyhq.com/linear/123/application", @"truthy": @NO},
            @{@"loc": @"about:blank", @"purl": @"https://jobs.ashbyhq.com/linear/123/application", @"truthy": @NO},
            @{@"loc": @"https://jobs.ashbyhq.com/linear/123/application", @"purl": @"https://jobs.ashbyhq.com/linear/123/application", @"truthy": @NO},
            @{@"loc": @"https://jobs.ashbyhq.com/linear/123/application", @"purl": @"https://jobs.ashbyhq.com/linear/123/application", @"truthy": @YES},
        ], nil, nil);
        if (![rA[@"ok"] boolValue] || [rA[@"polls"] intValue] != 4) {
            [failures addObject:[NSString stringWithFormat:@"Case A failed: %@", rA]];
        }

        // Case B: Bare-host trailing-slash canonicalization on commit
        NSDictionary *rB = simWait(@"example.com", @"https://example.com", @"url", @[
            @{@"loc": @"about:blank", @"purl": @"https://example.com", @"truthy": @NO},
            @{@"loc": @"https://example.com/", @"purl": @"https://example.com/", @"truthy": @YES},
        ], nil, nil);
        if (![rB[@"ok"] boolValue]) {
            [failures addObject:[NSString stringWithFormat:@"Case B failed: %@", rB]];
        }

        // Case C: Initial load redirect matching needle rebinds verifyExpr cleanly
        NSString *updVer = nil, *updUrl = nil;
        NSDictionary *rC = simWait(@"example.com/job", @"http://example.com/job", @"url", @[
            @{@"loc": @"about:blank", @"purl": @"http://example.com/job", @"truthy": @NO},
            @{@"loc": @"https://example.com/job/apply", @"purl": @"https://example.com/job/apply", @"truthy": @YES},
            @{@"loc": @"https://example.com/job/apply", @"purl": @"https://example.com/job/apply", @"truthy": @YES},
        ], &updVer, &updUrl);
        if (![rC[@"ok"] boolValue] || ![updUrl isEqualToString:@"https://example.com/job/apply"]) {
            [failures addObject:[NSString stringWithFormat:@"Case C failed: %@ updUrl=%@", rC, updUrl]];
        }

        // Case D: Tab genuinely changed to about:blank (pURL is blank) -> MUST fail tabChanged
        NSDictionary *rD = simWait(@"ashbyhq.com/linear", @"https://jobs.ashbyhq.com/linear/123/application", @"url", @[
            @{@"loc": @"about:blank", @"purl": @"about:blank", @"truthy": @NO},
        ], nil, nil);
        if ([rD[@"ok"] boolValue] || ![rD[@"tabChanged"] boolValue]) {
            [failures addObject:[NSString stringWithFormat:@"Case D failed: %@", rD]];
        }

        // Case E: Tab changed to another site -> MUST fail tabChanged
        NSDictionary *rE = simWait(@"ashbyhq.com/linear", @"https://jobs.ashbyhq.com/linear/123/application", @"url", @[
            @{@"loc": @"about:blank", @"purl": @"https://evil.example/", @"truthy": @NO},
        ], nil, nil);
        if ([rE[@"ok"] boolValue] || ![rE[@"tabChanged"] boolValue]) {
            [failures addObject:[NSString stringWithFormat:@"Case E failed: %@", rE]];
        }

        // Case F: Already-loaded page navigates/swaps to another URL (no about:blank) -> MUST still fail strict H3
        NSDictionary *rF = simWait(@"example.com", @"https://example.com/a", @"url", @[
            @{@"loc": @"https://example.com/b", @"purl": @"https://example.com/b", @"truthy": @YES},
        ], nil, nil);
        if ([rF[@"ok"] boolValue] || ![rF[@"tabChanged"] boolValue]) {
            [failures addObject:[NSString stringWithFormat:@"Case F failed: %@", rF]];
        }

        // Case G: Fixed target (W:T) skips provisional about:blank even when expr is truthy (readyState === complete)
        NSDictionary *rG = simWait(nil, nil, nil, @[
            @{@"loc": @"about:blank", @"purl": @"https://jobs.ashbyhq.com/linear/123", @"truthy": @YES},
            @{@"loc": @"https://jobs.ashbyhq.com/linear/123", @"purl": @"https://jobs.ashbyhq.com/linear/123", @"truthy": @YES},
        ], nil, nil);
        if (![rG[@"ok"] boolValue] || [rG[@"polls"] intValue] != 2) {
            [failures addObject:[NSString stringWithFormat:@"Case G failed: %@", rG]];
        }

        // Case H: Fixed target on intentional about:blank tab evaluates immediately on poll 1
        NSDictionary *rH = simWait(nil, nil, nil, @[
            @{@"loc": @"about:blank", @"purl": @"", @"truthy": @YES},
        ], nil, nil);
        if (![rH[@"ok"] boolValue] || [rH[@"polls"] intValue] != 1) {
            [failures addObject:[NSString stringWithFormat:@"Case H failed: %@", rH]];
        }

        if (failures.count > 0) {
            return [CmdResult rawErr:jsonEncode(@{@"ok": @NO, @"failures": failures}, NO) code:3];
        }
        return [CmdResult ok:jsonEncode(@{@"ok": @YES, @"cases": @8}, YES)];
    }

    // Internal deterministic focus + cursor restoration test hook (used by test_all.py on isolated AX fixtures, zero Safari touch)
    if ([cmd isEqualToString:@"_test-focus-restore"]) {
        if (args.count < 3) return [CmdResult fail:@"Usage: safari-ctl _test-focus-restore <pid1> <pid2>" code:1];
        pid_t pid1 = (pid_t)[args[1] intValue];
        pid_t pid2 = (pid_t)[args[2] intValue];
        if (pid1 <= 0 || pid2 <= 0 || pid1 == pid2) return [CmdResult fail:@"Expected two distinct positive PIDs" code:1];
        NSString *lockErr = nil;
        int lockFd = acquireOsInputLock(&lockErr);
        if (lockFd < 0) return [CmdResult fail:lockErr ?: @"OS input lock failed" code:2];

        BOOL toPid1 = (frontmostAppPid() == pid1) || restoreFrontmostApp(pid1, pid2);
        pid_t observed1 = frontmostAppPid();
        BOOL toPid2 = toPid1 && restoreFrontmostApp(pid2, pid1);
        pid_t observed2 = frontmostAppPid();
        CGPoint origCursor = CGPointZero;
        BOOL hasCursor = toPid2 && currentCursorLocation(&origCursor);
        BOOL movedObserved = NO;
        BOOL restoredObserved = NO;
        BOOL backToPid1 = NO;
        CGPoint restoredCursor = CGPointZero;
        if (hasCursor) {
            CGPoint offset = CGPointMake(origCursor.x + (origCursor.x > 100 ? -25.0 : 25.0),
                                         origCursor.y + (origCursor.y > 100 ? -25.0 : 25.0));
            if (cgMoveTo(offset)) {
                for (int attempt = 0; attempt < 15; attempt++) {
                    CGPoint p = CGPointZero;
                    if (currentCursorLocation(&p) && fabs(p.x - offset.x) <= 2.0 && fabs(p.y - offset.y) <= 2.0) {
                        movedObserved = YES;
                        break;
                    }
                    usleep(10000);
                }
            }
            // Exercise the exact shared restoreOsFocusAndCursor path used by click-os and drag
            backToPid1 = restoreOsFocusAndCursor(pid1, pid2, YES, origCursor, NO, NO);
            for (int attempt = 0; attempt < 15; attempt++) {
                if (currentCursorLocation(&restoredCursor) &&
                    fabs(restoredCursor.x - origCursor.x) <= 2.0 &&
                    fabs(restoredCursor.y - origCursor.y) <= 2.0) {
                    restoredObserved = YES;
                    break;
                }
                usleep(10000);
            }
        }
        pid_t observedBack = frontmostAppPid();
        releaseOsInputLock(lockFd);

        BOOL cursorOk = hasCursor && movedObserved && restoredObserved;
        BOOL ok = toPid1 && observed1 == pid1 && toPid2 && observed2 == pid2 && backToPid1 && observedBack == pid1 && cursorOk;
        NSDictionary *resp = @{
            @"ok": @(ok),
            @"observed1": @(observed1),
            @"observed2": @(observed2),
            @"observedBack": @(observedBack),
            @"toPid1": @(toPid1),
            @"toPid2": @(toPid2),
            @"backToPid1": @(backToPid1),
            @"movedObserved": @(movedObserved),
            @"restoredObserved": @(restoredObserved),
            @"cursorOk": @(cursorOk),
            @"orig": @[@(origCursor.x), @(origCursor.y)],
            @"restored": @[@(restoredCursor.x), @(restoredCursor.y)],
        };
        return ok ? [CmdResult ok:jsonEncode(resp, YES)] : [CmdResult rawErr:jsonEncode(resp, NO) code:3];
    }

    // Internal deterministic background screenshot tab-switch + window-matching test (zero Safari touch)
    if ([cmd isEqualToString:@"_test-bg-screenshot-tx"]) {
        NSMutableArray<NSString *> *failures = [NSMutableArray array];
        // 1. prevTab <= 0 fails closed without switching tabs
        __block NSMutableArray<NSNumber *> *selLog = [NSMutableArray array];
        NSString *e1 = nil; int c1 = 0;
        BOOL ok1 = bgScreenshotTabTransaction(2, NO, ^int{ return -1; }, ^BOOL(int t, NSString **e){ (void)e; [selLog addObject:@(t)]; return YES; },
            ^int(BOOL sw, NSString **e, int *c){ (void)sw; (void)e; (void)c; return 1; },
            ^BOOL(BOOL p, NSString **e, int *c){ (void)p; (void)e; (void)c; return YES; }, &e1, &c1);
        if (ok1 || c1 != 2 || selLog.count != 0) [failures addObject:@"case1 prevTab<=0 did not fail closed"];

        // 2. prevTab == targetTab: zero tab switches, painted=NO still ok on single-frame, fails on fullPage
        [selLog removeAllObjects];
        __block BOOL sawPainted2 = YES; NSString *e2 = nil; int c2 = 0;
        BOOL ok2 = bgScreenshotTabTransaction(3, NO, ^int{ return 3; }, ^BOOL(int t, NSString **e){ (void)e; [selLog addObject:@(t)]; return YES; },
            ^int(BOOL sw, NSString **e, int *c){ (void)e; (void)c; return sw ? 1 : 0; },
            ^BOOL(BOOL p, NSString **e, int *c){ (void)e; (void)c; sawPainted2 = p; return YES; }, &e2, &c2);
        if (!ok2 || sawPainted2 || selLog.count != 0) [failures addObject:@"case2 same-tab single-frame failed"];

        BOOL ok2fp = bgScreenshotTabTransaction(3, YES, ^int{ return 3; }, ^BOOL(int t, NSString **e){ (void)e; [selLog addObject:@(t)]; return YES; },
            ^int(BOOL sw, NSString **e, int *c){ (void)sw; (void)e; (void)c; return 0; },
            ^BOOL(BOOL p, NSString **e, int *c){ (void)p; (void)e; (void)c; return YES; }, &e2, &c2);
        if (ok2fp || c2 != 2) [failures addObject:@"case2b same-tab fullPage occluded did not fail"];

        // 3. prevTab != targetTab: switches to target, captures with painted=YES, restores prevTab
        [selLog removeAllObjects];
        __block BOOL sawPainted3 = NO; NSString *e3 = nil; int c3 = 0;
        BOOL ok3 = bgScreenshotTabTransaction(5, NO, ^int{ return 2; }, ^BOOL(int t, NSString **e){ (void)e; [selLog addObject:@(t)]; return YES; },
            ^int(BOOL sw, NSString **e, int *c){ (void)e; (void)c; return sw ? 1 : 0; },
            ^BOOL(BOOL p, NSString **e, int *c){ (void)e; (void)c; sawPainted3 = p; return p; }, &e3, &c3);
        if (!ok3 || !sawPainted3 || ![selLog isEqualToArray:@[@5, @2]]) [failures addObject:@"case3 switch+restore failed"];

        // 4. Paint timeout after switch -> restores prevTab and fails rc=2
        [selLog removeAllObjects];
        NSString *e4 = nil; int c4 = 0;
        BOOL ok4 = bgScreenshotTabTransaction(5, NO, ^int{ return 2; }, ^BOOL(int t, NSString **e){ (void)e; [selLog addObject:@(t)]; return YES; },
            ^int(BOOL sw, NSString **e, int *c){ (void)sw; (void)e; (void)c; return 0; },
            ^BOOL(BOOL p, NSString **e, int *c){ (void)p; (void)e; (void)c; return YES; }, &e4, &c4);
        if (ok4 || c4 != 2 || ![selLog isEqualToArray:@[@5, @2]]) [failures addObject:@"case4 paint-fail did not restore"];

        // 5. Capture fail + restore fail -> surfaces both errors
        [selLog removeAllObjects];
        NSString *e5 = nil; int c5 = 0;
        BOOL ok5 = bgScreenshotTabTransaction(5, NO, ^int{ return 2; }, ^BOOL(int t, NSString **e){
                [selLog addObject:@(t)];
                if (t == 2) { if (e) *e = @"tab gone"; return NO; }
                return YES;
            },
            ^int(BOOL sw, NSString **e, int *c){ (void)sw; (void)e; (void)c; return 1; },
            ^BOOL(BOOL p, NSString **e, int *c){ (void)p; if (e) *e = @"cap err"; if (c) *c = 3; return NO; }, &e5, &c5);
        if (ok5 || c5 != 3 || ![e5 containsString:@"cap err"] || ![e5 containsString:@"tab gone"]) [failures addObject:@"case5 dual error not surfaced"];

        // 6. Capture ok + restore fail -> returns failure rc=3
        [selLog removeAllObjects];
        NSString *e6 = nil; int c6 = 0;
        BOOL ok6 = bgScreenshotTabTransaction(5, NO, ^int{ return 2; }, ^BOOL(int t, NSString **e){
                [selLog addObject:@(t)];
                if (t == 2) { if (e) *e = @"restore err"; return NO; }
                return YES;
            },
            ^int(BOOL sw, NSString **e, int *c){ (void)sw; (void)e; (void)c; return 1; },
            ^BOOL(BOOL p, NSString **e, int *c){ (void)p; (void)e; (void)c; return YES; }, &e6, &c6);
        if (ok6 || c6 != 3 || ![e6 containsString:@"restore err"]) [failures addObject:@"case6 restore fail not surfaced"];

        // 7. Uncertain select failure (selectTab applies switch to 5 then returns timeout error) -> re-reads & restores 2
        [selLog removeAllObjects];
        __block int simTab = 2; NSString *e7 = nil; int c7 = 0;
        BOOL ok7 = bgScreenshotTabTransaction(5, NO, ^int{ return simTab; }, ^BOOL(int t, NSString **e){
                [selLog addObject:@(t)];
                simTab = t;
                if (t == 5) { if (e) *e = @"AE -1712"; return NO; }
                return YES;
            },
            ^int(BOOL sw, NSString **e, int *c){ (void)sw; (void)e; (void)c; return 1; },
            ^BOOL(BOOL p, NSString **e, int *c){ (void)p; (void)e; (void)c; return YES; }, &e7, &c7);
        if (ok7 || c7 != 2 || simTab != 2 || ![selLog isEqualToArray:@[@5, @2]]) [failures addObject:@"case7 uncertain select did not restore"];

        // 7b. Double timeout (selectTab fails AND getCurTab fails -> curAfter == -1) -> still attempts defensive restore
        [selLog removeAllObjects];
        __block int simCalls7b = 0; NSString *e7b = nil; int c7b = 0;
        BOOL ok7b = bgScreenshotTabTransaction(5, NO, ^int{ return (++simCalls7b == 1) ? 2 : -1; }, ^BOOL(int t, NSString **e){
                [selLog addObject:@(t)];
                if (t == 5) { if (e) *e = @"AE -1712"; return NO; }
                return YES;
            },
            ^int(BOOL sw, NSString **e, int *c){ (void)sw; (void)e; (void)c; return 1; },
            ^BOOL(BOOL p, NSString **e, int *c){ (void)p; (void)e; (void)c; return YES; }, &e7b, &c7b);
        if (ok7b || c7b != 2 || ![selLog isEqualToArray:@[@5, @2]]) [failures addObject:@"case7b double-timeout did not attempt restore"];

        // 8. Window matching: AE window id -> kCGWindowNumber exact match (identical titles, minimized twin,
        //    unnamed windows without Screen Recording) + exact title fallback when expectedWindowId == 0.
        NSString *we = nil;
        NSDictionary *wInbox2 = @{(NSString *)kCGWindowName: @"Inbox (2)", (NSString *)kCGWindowNumber: @101};
        NSDictionary *wWinA = @{(NSString *)kCGWindowName: @"WinA", (NSString *)kCGWindowNumber: @102};
        NSDictionary *wWinC = @{(NSString *)kCGWindowName: @"WinC", (NSString *)kCGWindowNumber: @103};
        NSDictionary *wInboxA = @{(NSString *)kCGWindowName: @"Inbox", (NSString *)kCGWindowNumber: @104};
        NSDictionary *wInboxB = @{(NSString *)kCGWindowName: @"Inbox — Safari", (NSString *)kCGWindowNumber: @105};
        NSDictionary *wUnnamed1 = @{(NSString *)kCGWindowName: @"", (NSString *)kCGWindowNumber: @106};
        NSDictionary *wUnnamed2 = @{(NSString *)kCGWindowName: @"", (NSString *)kCGWindowNumber: @107};
        // Exact windowId matching
        if (pickSafariWindowFromList(@[wInboxA], 1, 999, @"Inbox", YES, &we) != nil) [failures addObject:@"case8a minimized Inbox matched visible twin Inbox"];
        NSDictionary *pTwin = pickSafariWindowFromList(@[wInboxA, wInboxB], 2, 105, @"Inbox", YES, &we);
        if ([pTwin[(NSString *)kCGWindowNumber] intValue] != 105) [failures addObject:@"case8b exact windowId failed on duplicate titles"];
        NSDictionary *pUnnamedById = pickSafariWindowFromList(@[wUnnamed1, wUnnamed2], 2, 107, @"Inbox", YES, &we);
        if ([pUnnamedById[(NSString *)kCGWindowNumber] intValue] != 107) [failures addObject:@"case8c unnamed windows windowId match failed"];
        // Title fallback (expectedWindowId == 0)
        if (pickSafariWindowFromList(@[wInbox2], 1, 0, @"Inbox", YES, &we) != nil) [failures addObject:@"case8d fallback Inbox matched Inbox (2)"];
        if (pickSafariWindowFromList(@[wWinA, wWinC], 2, 0, @"Target", NO, &we) != nil) [failures addObject:@"case8e fallback minimized win2 picked win3"];
        if (pickSafariWindowFromList(@[wInboxA, wInboxB], 1, 0, @"Inbox", YES, &we) != nil) [failures addObject:@"case8f fallback ambiguous Inbox accepted"];
        NSDictionary *pExact = pickSafariWindowFromList(@[wWinA, wInboxA], 1, 0, @"Inbox", YES, &we);
        if ([pExact[(NSString *)kCGWindowNumber] intValue] != 104) [failures addObject:@"case8g fallback exact Inbox match failed"];
        NSDictionary *pUnnamed = pickSafariWindowFromList(@[wUnnamed1], 1, 0, @"Inbox", YES, &we);
        if ([pUnnamed[(NSString *)kCGWindowNumber] intValue] != 106) [failures addObject:@"case8h single unnamed fallback failed"];
        NSDictionary *pUnnamedTwo = pickSafariWindowFromList(@[wUnnamed1, wUnnamed2], 2, 0, @"Inbox", NO, &we);
        if ([pUnnamedTwo[(NSString *)kCGWindowNumber] intValue] != 107) [failures addObject:@"case8i two unnamed non-strict fallback failed"];

        if (failures.count > 0) return [CmdResult rawErr:jsonEncode(@{@"ok": @NO, @"failures": failures}, NO) code:3];
        return [CmdResult ok:jsonEncode(@{@"ok": @YES, @"cases": @9}, YES)];
    }

    // Internal deterministic stitch test hook (used by test_all.py without touching Safari)
    if ([cmd isEqualToString:@"_test-stitch"]) {
        if (args.count < 5) return [CmdResult fail:@"Usage: safari-ctl _test-stitch <out.png> <topCropPx> <deltasCsv> [--bottom PX] <tile1.png> [tile2.png ...]" code:1];
        NSString *outPath = resolveFilePath(args[1], cwd);
        int topCropPx = [args[2] intValue];
        int bottomCropPx = 0;
        NSMutableArray<NSNumber *> *deltas = [NSMutableArray array];
        for (NSString *part in [args[3] componentsSeparatedByString:@","]) {
            [deltas addObject:@([part intValue])];
        }
        NSMutableArray<NSString *> *tiles = [NSMutableArray array];
        for (NSUInteger i = 4; i < args.count; i++) {
            if ([args[i] isEqualToString:@"--bottom"] && i + 1 < args.count) {
                bottomCropPx = [args[++i] intValue];
            } else {
                [tiles addObject:resolveFilePath(args[i], cwd)];
            }
        }
        int ow = 0, oh = 0; NSString *sErr = nil;
        if (!stitchTilesVertical(tiles, topCropPx, bottomCropPx, deltas, outPath, &ow, &oh, &sErr)) {
            return [CmdResult fail:sErr ?: @"Stitch failed" code:3];
        }
        return [CmdResult ok:jsonEncode(@{@"ok": @YES, @"path": outPath, @"width": @(ow), @"height": @(oh), @"tiles": @(tiles.count)}, YES)];
    }

    if ([cmd isEqualToString:@"tabs"]) {
        NSMutableSet *bools = [NSMutableSet set];
        NSString *argErr = nil;
        NSMutableArray *pos = parseCmdArgs(args, 1, [NSSet setWithArray:@[@"--tsv", @"--urls", @"--compact"]], [NSSet set], NO, bools, nil, nil, &argErr);
        if (!pos) return [CmdResult fail:argErr code:1];
        NSString *needle = pos.count >= 1 ? pos[0] : @"";
        BOOL tsv = [bools containsObject:@"--tsv"];
        BOOL compact = [bools containsObject:@"--compact"];
        if (tsv && compact) return [CmdResult fail:@"Cannot combine --tsv and --compact" code:1];
        BOOL urlsOnly = [bools containsObject:@"--urls"];
        NSString *(^compactSanitize)(NSString *) = ^NSString *(NSString *raw) {
            if (!raw || raw.length == 0) return @"";
            NSMutableString *ms = [NSMutableString stringWithCapacity:raw.length];
            BOOL pendingSpace = NO, emitted = NO;
            for (NSUInteger i = 0; i < raw.length; i++) {
                unichar c = [raw characterAtIndex:i];
                if (c <= 0x20 || (c >= 0x7F && c <= 0x9F) || c == 0x2028 || c == 0x2029) {
                    if (emitted) pendingSpace = YES;
                    continue;
                }
                if (pendingSpace) { [ms appendString:@" "]; pendingSpace = NO; }
                if (c >= 0xD800 && c <= 0xDBFF) {
                    if (i + 1 < raw.length) {
                        unichar lo = [raw characterAtIndex:i + 1];
                        if (lo >= 0xDC00 && lo <= 0xDFFF) {
                            unichar pair[2] = { c, lo };
                            [ms appendString:[NSString stringWithCharacters:pair length:2]];
                            i++;
                            emitted = YES;
                            continue;
                        }
                    }
                    [ms appendString:@"\uFFFD"];
                    emitted = YES;
                    continue;
                }
                if (c >= 0xDC00 && c <= 0xDFFF) {
                    [ms appendString:@"\uFFFD"];
                    emitted = YES;
                    continue;
                }
                [ms appendFormat:@"%C", c];
                emitted = YES;
            }
            return ms;
        };
        if (urlsOnly) {
            // Ultra-fast 1-AE path: fetches ONLY pURL across all windows (~6-8 ms total!)
            __block NSArray *urls = nil;
            __block NSString *uErr = nil;
            dispatch_sync(gAEQueue, ^{ urls = aeGetAllTabPropLocked('pURL', &uErr); });
            if (!urls) return [CmdResult fail:uErr code:2];
            updateKnownTabsFromArrays(urls, nil, -1);
            NSString *q = needle.lowercaseString;
            NSMutableArray *out = [NSMutableArray array];
            for (NSUInteger w = 0; w < urls.count; w++) {
                NSArray *wu = urls[w];
                for (NSUInteger t = 0; t < wu.count; t++) {
                    NSString *u = wu[t];
                    if (q.length == 0 || [u.lowercaseString containsString:q]) {
                        [out addObject:@{@"window": @((int)w + 1), @"tab": @((int)t + 1), @"url": u}];
                    }
                }
            }
            if (compact) {
                NSMutableArray *lines = [NSMutableArray arrayWithCapacity:out.count];
                for (NSDictionary *t in out) {
                    [lines addObject:[NSString stringWithFormat:@"%@:%@ %@", t[@"window"], t[@"tab"], compactSanitize(t[@"url"])]];
                }
                return [CmdResult ok:[lines componentsJoinedByString:@"\n"]];
            }
            if (tsv) {
                NSMutableArray *lines = [NSMutableArray arrayWithCapacity:out.count];
                for (NSDictionary *t in out) {
                    [lines addObject:[NSString stringWithFormat:@"%@\t%@\t0\t%@\t", t[@"window"], t[@"tab"], t[@"url"]]];
                }
                return [CmdResult ok:[lines componentsJoinedByString:@"\n"]];
            }
            return [CmdResult ok:jsonEncode(out, YES)];
        }
        NSString *err = nil;
        NSArray *tabs = listTabsSync(needle, &err);
        if (!tabs) return [CmdResult fail:err code:2];
        if (compact) {
            NSMutableArray *lines = [NSMutableArray arrayWithCapacity:tabs.count];
            for (NSDictionary *t in tabs) {
                NSString *star = [t[@"active"] boolValue] ? @"*" : @"";
                NSString *u = compactSanitize(t[@"url"]);
                NSString *ti = compactSanitize(t[@"title"]);
                if (ti.length > 0) {
                    [lines addObject:[NSString stringWithFormat:@"%@:%@%@ %@ %@", t[@"window"], t[@"tab"], star, u, ti]];
                } else {
                    [lines addObject:[NSString stringWithFormat:@"%@:%@%@ %@", t[@"window"], t[@"tab"], star, u]];
                }
            }
            return [CmdResult ok:[lines componentsJoinedByString:@"\n"]];
        }
        if (tsv) {
            NSMutableArray *lines = [NSMutableArray arrayWithCapacity:tabs.count];
            for (NSDictionary *t in tabs) {
                [lines addObject:[NSString stringWithFormat:@"%@\t%@\t%d\t%@\t%@",
                    t[@"window"], t[@"tab"], [t[@"active"] boolValue] ? 1 : 0, t[@"url"], t[@"title"]]];
            }
            return [CmdResult ok:[lines componentsJoinedByString:@"\n"]];
        }
        return [CmdResult ok:jsonEncode(tabs, YES)];
    }

    if ([cmd isEqualToString:@"snapshot"]) {
        NSMutableSet *bools = [NSMutableSet set];
        NSMutableDictionary *vals = [NSMutableDictionary dictionary];
        NSString *argErr = nil;
        NSMutableArray *pos = parseCmdArgs(args, 1, [NSSet setWithArray:@[@"--interactive-only", @"--interactive", @"--compact", @"--diff", @"--main"]],
            [NSSet setWithArray:@[@"--max-text", @"--max", @"--max-refs", @"--selector", @"--scope", @"--query"]], YES, bools, vals, nil, &argErr);
        if (!pos) return [CmdResult fail:argErr code:1];
        if (!validateLimitFlags(vals, &argErr)) return [CmdResult fail:argErr code:1];
        if (pos.count < 1) return [CmdResult fail:@"Usage: safari-ctl snapshot <target> [--max-text|--max 4000] [--max-refs 150] [--selector|--scope CSS] [--main] [--query STR] [--interactive-only|--interactive] [--compact] [--diff]" code:1];
        NSString *target = pos[0];
        BOOL compact = [bools containsObject:@"--compact"];
        NSString *call = snapshotCallJS(vals, bools);
        int w = 1, t = 0, code = 0; NSString *err = nil;
        NSString *raw = evalRuntimeTarget(target, call, NO, NO, 20.0, &w, &t, &err, &code);
        if (!raw) return [CmdResult fail:err code:code];
        id parsedObj = jsonParse(raw);
        if (![parsedObj isKindOfClass:[NSDictionary class]]) return [CmdResult fail:@"Invalid JSON from snapshot" code:3];
        NSMutableDictionary *parsed = [parsedObj mutableCopy];
        if (parsed[@"ok"] != nil && ![parsed[@"ok"] boolValue]) {
            return [CmdResult rawErr:jsonEncode(parsed, NO) code:3];
        }
        if (compact && [parsed[@"compact"] isKindOfClass:[NSString class]]) {
            return [CmdResult ok:(NSString *)parsed[@"compact"]];
        }
        int reportTab = (t > 0) ? t : resolveActiveTabIndexCached([parsed[@"url"] isKindOfClass:[NSString class]] ? parsed[@"url"] : nil);
        parsed[@"window"] = @(w);
        parsed[@"tab"] = @(reportTab);
        return [CmdResult ok:jsonEncode(parsed, YES)];
    }

    if ([cmd isEqualToString:@"snapshot-all"]) {
        NSMutableSet *bools = [NSMutableSet set];
        NSMutableDictionary *vals = [NSMutableDictionary dictionary];
        NSString *argErr = nil;
        NSMutableArray *pos = parseCmdArgs(args, 1, [NSSet setWithArray:@[@"--interactive-only", @"--interactive", @"--compact"]],
            [NSSet setWithArray:@[@"--max-text", @"--max", @"--max-refs", @"--timeout"]], NO, bools, vals, nil, &argErr);
        if (!pos) return [CmdResult fail:argErr code:1];
        if (!validateLimitFlags(vals, &argErr)) return [CmdResult fail:argErr code:1];
        NSString *needle = pos.count >= 1 ? pos[0] : @"";
        BOOL compact = [bools containsObject:@"--compact"];
        NSMutableDictionary *effVals = [vals mutableCopy];
        if (!effVals[@"--max-text"] && !effVals[@"--max"]) effVals[@"--max-text"] = @"2000";
        if (!effVals[@"--max-refs"]) effVals[@"--max-refs"] = @"80";
        NSMutableArray *tabs = [NSMutableArray array];
        if (needle.length == 0) {
            NSArray *urls = nil; int activeIdx = -1; NSString *uErr = nil;
            if (!aeListTabs(&urls, NULL, &activeIdx, &uErr)) return [CmdResult fail:uErr code:2];
            updateKnownTabsFromArrays(urls, nil, activeIdx);
            for (NSUInteger w = 0; w < urls.count; w++) {
                NSArray *wu = urls[w];
                for (NSUInteger t = 0; t < wu.count; t++) {
                    int idx = (int)t + 1;
                    [tabs addObject:@{@"window": @((int)w + 1), @"tab": @(idx), @"active": @(w == 0 && idx == activeIdx), @"url": wu[t], @"title": @""}];
                }
            }
        } else {
            NSString *err = nil;
            NSArray *listed = listTabsSync(needle, &err);
            if (!listed) return [CmdResult fail:err code:2];
            [tabs addObjectsFromArray:listed];
        }
        NSString *snapCall = snapshotCallJS(effVals, bools);
        NSString *ready = runtimeReadyExpr();
        NSString *bootAndSnap = [NSString stringWithFormat:@"if(!(%@)){%@;}\n%@", ready, runtimeBootPrefix(), snapCall];
        NSString *fastSnap = [NSString stringWithFormat:@"(%@)?(%@):\"__NEED_INIT__\"", ready, snapCall];
        NSMutableDictionary<NSNumber *, NSString *> *raws = [NSMutableDictionary dictionary];
        NSMutableDictionary<NSNumber *, NSString *> *errs = [NSMutableDictionary dictionary];
        aePipeline(tabs.count, 20.0, ^OSStatus(NSUInteger i, pid_t pid, AppleEvent *evt) {
            int w = [tabs[i][@"window"] intValue], t = [tabs[i][@"tab"] intValue];
            NSString *js = isRuntimeLikelyLoaded(w, t, tabs[i][@"url"] ?: @"") ? fastSnap : bootAndSnap;
            return buildTabJSEvent(pid, w, t, js, evt);
        }, ^(NSUInteger i, const AppleEvent *reply, OSStatus err) {
            NSString *e = aeExtractReplyError(reply, err);
            if (e) errs[@(i)] = e; else raws[@(i)] = parseTextReply(reply);
        });
        // Pipeline any tabs that needed runtime init in a single second round (never sequential!)
        NSMutableArray<NSNumber *> *needInit = [NSMutableArray array];
        for (NSUInteger i = 0; i < tabs.count; i++) {
            if ([raws[@(i)] isEqualToString:@"__NEED_INIT__"]) [needInit addObject:@(i)];
            else if (raws[@(i)].length > 0 && !errs[@(i)]) {
                markRuntimeLoaded([tabs[i][@"window"] intValue], [tabs[i][@"tab"] intValue], tabs[i][@"url"] ?: @"");
            }
        }
        if (needInit.count > 0) {
            aePipeline(needInit.count, 20.0, ^OSStatus(NSUInteger k, pid_t pid, AppleEvent *evt) {
                NSUInteger i = [needInit[k] unsignedIntegerValue];
                return buildTabJSEvent(pid, [tabs[i][@"window"] intValue], [tabs[i][@"tab"] intValue], bootAndSnap, evt);
            }, ^(NSUInteger k, const AppleEvent *reply, OSStatus err) {
                NSUInteger i = [needInit[k] unsignedIntegerValue];
                NSString *e = aeExtractReplyError(reply, err);
                if (e) errs[@(i)] = e; else {
                    raws[@(i)] = parseTextReply(reply);
                    markRuntimeLoaded([tabs[i][@"window"] intValue], [tabs[i][@"tab"] intValue], tabs[i][@"url"] ?: @"");
                }
            });
        }
        if (compact) {
            NSMutableArray<NSString *> *sections = [NSMutableArray arrayWithCapacity:tabs.count];
            for (NSUInteger i = 0; i < tabs.count; i++) {
                NSDictionary *tab = tabs[i];
                int w = [tab[@"window"] intValue], t = [tab[@"tab"] intValue];
                NSString *raw = raws[@(i)];
                NSDictionary *p = raw ? jsonParse(raw) : nil;
                if ([p isKindOfClass:[NSDictionary class]] && [p[@"compact"] isKindOfClass:[NSString class]]) {
                    [sections addObject:[NSString stringWithFormat:@"=== %d:%d%@ ===\n%@", w, t, [tab[@"active"] boolValue] ? @" *" : @"", p[@"compact"]]];
                } else {
                    [sections addObject:[NSString stringWithFormat:@"=== %d:%d%@ ===\nERROR: %@", w, t, [tab[@"active"] boolValue] ? @" *" : @"", errs[@(i)] ?: @"UNREADABLE"]];
                }
            }
            return [CmdResult ok:[sections componentsJoinedByString:@"\n\n"]];
        }
        NSMutableArray *results = [NSMutableArray arrayWithCapacity:tabs.count];
        for (NSUInteger i = 0; i < tabs.count; i++) {
            NSDictionary *tab = tabs[i];
            int w = [tab[@"window"] intValue], t = [tab[@"tab"] intValue];
            NSString *raw = raws[@(i)];
            id parsedObj = raw ? jsonParse(raw) : nil;
            if ([parsedObj isKindOfClass:[NSDictionary class]]) {
                NSMutableDictionary *p = [parsedObj mutableCopy];
                p[@"window"] = @(w); p[@"tab"] = @(t); p[@"active"] = tab[@"active"];
                [results addObject:p];
            } else {
                [results addObject:@{@"window": @(w), @"tab": @(t), @"url": tab[@"url"], @"title": tab[@"title"], @"error": errs[@(i)] ?: @"UNREADABLE"}];
            }
        }
        return [CmdResult ok:jsonEncode(@{@"ok": @YES, @"count": @(results.count), @"tabs": results}, YES)];
    }

    if ([cmd isEqualToString:@"read"]) {
        NSMutableSet *bools = [NSMutableSet set];
        NSMutableDictionary *vals = [NSMutableDictionary dictionary];
        NSString *argErr = nil;
        NSMutableArray *pos = parseCmdArgs(args, 1, [NSSet setWithArray:@[@"--links", @"--forms", @"--buttons", @"--compact", @"--main", @"--meta"]],
            [NSSet setWithArray:@[@"--max", @"--selector", @"--scope", @"--find", @"--grep", @"--context"]], YES, bools, vals, nil, &argErr);
        if (!pos) return [CmdResult fail:argErr code:1];
        if (!validateLimitFlags(vals, &argErr)) return [CmdResult fail:argErr code:1];
        if (pos.count < 1) return [CmdResult fail:@"Usage: safari-ctl read <target> [--max 12000] [--selector|--scope CSS] [--main] [--meta] [--find|--grep STR] [--context N] [--links] [--forms] [--buttons] [--compact]" code:1];
        NSString *target = pos[0];
        NSInteger maxChars = vals[@"--max"] ? [vals[@"--max"] integerValue] : 12000;
        BOOL links = [bools containsObject:@"--links"];
        BOOL forms = [bools containsObject:@"--forms"];
        BOOL buttons = [bools containsObject:@"--buttons"];
        BOOL compact = [bools containsObject:@"--compact"];
        BOOL useMain = [bools containsObject:@"--main"];
        BOOL wantMeta = [bools containsObject:@"--meta"];
        NSString *sel = vals[@"--selector"] ?: vals[@"--scope"];
        NSString *findStr = vals[@"--find"] ?: vals[@"--grep"];
        NSInteger ctxLines = 2;
        if (vals[@"--context"]) {
            NSScanner *sc = [NSScanner scannerWithString:vals[@"--context"]];
            if (![sc scanInteger:&ctxLines] || !sc.isAtEnd || ctxLines < 0 || ctxLines > 20) {
                return [CmdResult fail:@"--context must be an integer between 0 and 20" code:1];
            }
        }
        NSMutableDictionary *rOpts = [@{@"max": @(maxChars), @"links": @(links), @"forms": @(forms), @"buttons": @(buttons), @"compact": @(compact)} mutableCopy];
        if (sel.length > 0) rOpts[@"selector"] = sel;
        if (useMain) rOpts[@"main"] = @YES;
        if (wantMeta) rOpts[@"meta"] = @YES;
        if (findStr.length > 0) { rOpts[@"find"] = findStr; rOpts[@"context"] = @(ctxLines); }
        NSString *optsJson = jsonEncode(rOpts, NO);
        NSString *call = [NSString stringWithFormat:@"window.__sctl.read(%@)", optsJson];
        int w = 1, t = 0, code = 0; NSString *err = nil;
        NSString *raw = nil;
        BOOL hasScopeOrFind = (sel.length > 0 || useMain || wantMeta || findStr.length > 0);
        if (!links && !forms && !buttons && !hasScopeOrFind) {
            NSString *needFullTok = uniqueSentinel(@"NEED_FULL_READ");
            NSString *fastReadJs = buildFastInlineReadJS(maxChars, needFullTok);
            raw = evalRawTarget(target, fastReadJs, NO, 20.0, &w, &t, &err, &code);
            if (raw && [raw isEqualToString:needFullTok]) {
                raw = evalRuntimeOnConcreteTab(w, t, call, NO, 20.0, &err, &code);
            }
        } else {
            raw = evalRuntimeTarget(target, call, NO, NO, 20.0, &w, &t, &err, &code);
        }
        if (!raw) return [CmdResult fail:err code:code];
        id parsedObj = jsonParse(raw);
        if (![parsedObj isKindOfClass:[NSDictionary class]]) return [CmdResult fail:@"Invalid JSON from read" code:3];
        NSMutableDictionary *parsed = [parsedObj mutableCopy];
        if (parsed[@"ok"] != nil && ![parsed[@"ok"] boolValue]) {
            return [CmdResult rawErr:jsonEncode(parsed, NO) code:3];
        }
        if (compact) {
            if (!links && !forms && !buttons && [parsed[@"compact"] isKindOfClass:[NSString class]]) {
                return [CmdResult ok:(NSString *)parsed[@"compact"]];
            }
            NSString *title = [parsed[@"title"] isKindOfClass:[NSString class]] ? parsed[@"title"] : @"";
            NSString *url = [parsed[@"url"] isKindOfClass:[NSString class]] ? parsed[@"url"] : @"";
            NSString *txt = [parsed[@"text"] isKindOfClass:[NSString class]] ? parsed[@"text"] : @"";
            NSString *metaDesc = [parsed[@"metaDescription"] isKindOfClass:[NSString class]] ? parsed[@"metaDescription"] : @"";
            if (!findStr.length && metaDesc.length > 0 && [txt rangeOfString:metaDesc].location == NSNotFound) {
                txt = txt.length > 0 ? [NSString stringWithFormat:@"meta: %@\n%@", metaDesc, txt] : [NSString stringWithFormat:@"meta: %@", metaDesc];
            }
            NSString *trunc = [parsed[@"truncated"] boolValue] ? @" [truncated]" : @"";
            NSMutableString *out = [NSMutableString stringWithFormat:@"# %@ | %@%@\n%@", title, url, trunc, txt];
            NSArray *lArr = [parsed[@"links"] isKindOfClass:[NSArray class]] ? parsed[@"links"] : nil;
            if (lArr.count > 0) {
                [out appendString:@"\n## links"];
                for (NSDictionary *l in lArr) {
                    if ([l isKindOfClass:[NSDictionary class]]) {
                        [out appendFormat:@"\n- %@ | %@", l[@"text"] ?: @"", l[@"href"] ?: @""];
                    }
                }
            }
            NSArray *fArr = [parsed[@"forms"] isKindOfClass:[NSArray class]] ? parsed[@"forms"] : nil;
            if (fArr.count > 0) {
                [out appendString:@"\n## forms"];
                for (NSDictionary *f in fArr) {
                    if ([f isKindOfClass:[NSDictionary class]]) {
                        NSString *fid = [f[@"id"] isKindOfClass:[NSString class]] ? f[@"id"] : @"";
                        NSString *fname = [f[@"name"] isKindOfClass:[NSString class]] ? f[@"name"] : @"";
                        NSString *ident = fid.length > 0 ? [NSString stringWithFormat:@"#%@", fid] : (fname.length > 0 ? [NSString stringWithFormat:@"[%@]", fname] : @"");
                        NSString *ftype = [f[@"type"] isKindOfClass:[NSString class]] ? f[@"type"] : @"";
                        BOOL isCheck = [ftype isEqualToString:@"checkbox"] || [ftype isEqualToString:@"radio"];
                        NSString *valPart = isCheck
                            ? ([f[@"checked"] boolValue] ? @"[checked]" : @"[unchecked]")
                            : [NSString stringWithFormat:@"val=%@", f[@"value"] ?: @""];
                        NSString *reqPart = [f[@"required"] boolValue] ? @" req" : @"";
                        [out appendFormat:@"\n- %@(%@) %@ %@ %@%@", f[@"tag"] ?: @"", ftype, ident, f[@"label"] ?: @"", valPart, reqPart];
                    }
                }
            }
            NSArray *bArr = [parsed[@"buttons"] isKindOfClass:[NSArray class]] ? parsed[@"buttons"] : nil;
            if (bArr.count > 0) {
                [out appendString:@"\n## buttons"];
                for (NSDictionary *b in bArr) {
                    if ([b isKindOfClass:[NSDictionary class]]) {
                        [out appendFormat:@"\n- %@ #%@ %@%@", b[@"tag"] ?: @"", b[@"id"] ?: @"", b[@"text"] ?: @"", [b[@"disabled"] boolValue] ? @" [dis]" : @""];
                    }
                }
            }
            return [CmdResult ok:out];
        }
        int reportTab = (t > 0) ? t : resolveActiveTabIndexCached([parsed[@"url"] isKindOfClass:[NSString class]] ? parsed[@"url"] : nil);
        if (parsed[@"ok"] == nil) parsed[@"ok"] = @YES;
        parsed[@"window"] = @(w);
        parsed[@"tab"] = @(reportTab);
        return [CmdResult ok:jsonEncode(parsed, YES)];
    }

    if ([cmd isEqualToString:@"read-all"]) {
        NSMutableSet *bools = [NSMutableSet set];
        NSMutableDictionary *vals = [NSMutableDictionary dictionary];
        NSString *argErr = nil;
        NSMutableArray *pos = parseCmdArgs(args, 1, [NSSet setWithArray:@[@"--compact"]],
            [NSSet setWithArray:@[@"--max", @"--timeout"]], NO, bools, vals, nil, &argErr);
        if (!pos) return [CmdResult fail:argErr code:1];
        if (!validateLimitFlags(vals, &argErr)) return [CmdResult fail:argErr code:1];
        NSString *needle = pos.count >= 1 ? pos[0] : @"";
        NSInteger maxChars = vals[@"--max"] ? [vals[@"--max"] integerValue] : 4000;
        BOOL compact = [bools containsObject:@"--compact"];
        // Fast path for read-all: skip pnam AE when needle is empty (each readable tab returns document.title!)
        NSMutableArray *tabs = [NSMutableArray array];
        if (needle.length == 0) {
            NSArray *urls = nil;
            int activeIdx = -1;
            NSString *uErr = nil;
            if (!aeListTabs(&urls, NULL, &activeIdx, &uErr)) return [CmdResult fail:uErr code:2];
            updateKnownTabsFromArrays(urls, nil, activeIdx);
            for (NSUInteger w = 0; w < urls.count; w++) {
                NSArray *wu = urls[w];
                for (NSUInteger t = 0; t < wu.count; t++) {
                    int idx = (int)t + 1;
                    [tabs addObject:@{@"window": @((int)w + 1), @"tab": @(idx), @"active": @(w == 0 && idx == activeIdx), @"url": wu[t], @"title": @""}];
                }
            }
        } else {
            NSString *err = nil;
            NSArray *listed = listTabsSync(needle, &err);
            if (!listed) return [CmdResult fail:err code:2];
            [tabs addObjectsFromArray:listed];
        }
        // Zero-injection 1-AE inline H7-safe reader: skips injecting 60 KB runtime into every read-only tab!
        NSString *fullCall = [NSString stringWithFormat:@"window.__sctl.read(%@)",
            jsonEncode(@{@"max": @(maxChars), @"links": @NO, @"forms": @NO, @"buttons": @NO}, NO)];
        NSString *needFullTok = uniqueSentinel(@"NEED_FULL_READ");
        NSString *fastReadJs = buildFastInlineReadJS(maxChars, needFullTok);

        NSMutableDictionary<NSNumber *, NSString *> *raws = [NSMutableDictionary dictionary];
        NSMutableDictionary<NSNumber *, NSString *> *errs = [NSMutableDictionary dictionary];
        aePipeline(tabs.count, 15.0, ^OSStatus(NSUInteger i, pid_t pid, AppleEvent *evt) {
            return buildTabJSEvent(pid, [tabs[i][@"window"] intValue], [tabs[i][@"tab"] intValue], fastReadJs, evt);
        }, ^(NSUInteger i, const AppleEvent *reply, OSStatus err) {
            NSString *e = aeExtractReplyError(reply, err);
            if (e) errs[@(i)] = e; else raws[@(i)] = parseTextReply(reply);
        });

        NSMutableArray *results = [NSMutableArray arrayWithCapacity:tabs.count];
        for (NSUInteger i = 0; i < tabs.count; i++) {
            NSDictionary *tab = tabs[i];
            int w = [tab[@"window"] intValue], t = [tab[@"tab"] intValue];
            NSString *rErr = errs[@(i)]; int rCode = 0;
            NSString *raw = raws[@(i)];
            if (raw && [raw isEqualToString:needFullTok]) {
                raw = evalRuntimeOnConcreteTab(w, t, fullCall, NO, 15.0, &rErr, &rCode);
            }
            if (raw) {
                NSMutableDictionary *p = [jsonParse(raw) mutableCopy];
                if ([p isKindOfClass:[NSDictionary class]]) {
                    p[@"window"] = @(w);
                    p[@"tab"] = @(t);
                    p[@"active"] = tab[@"active"];
                    [results addObject:p];
                    continue;
                }
                [results addObject:@{@"window": @(w), @"tab": @(t), @"url": tab[@"url"], @"title": tab[@"title"], @"error": @"PARSE_FAILED"}];
            } else {
                [results addObject:@{@"window": @(w), @"tab": @(t), @"url": tab[@"url"], @"title": tab[@"title"], @"error": rErr ?: @"UNREADABLE"}];
            }
        }
        if (compact) {
            NSMutableArray<NSString *> *sections = [NSMutableArray arrayWithCapacity:results.count];
            for (NSDictionary *r in results) {
                NSString *star = [r[@"active"] boolValue] ? @" *" : @"";
                if (r[@"error"]) {
                    [sections addObject:[NSString stringWithFormat:@"=== %@:%@%@ | %@ ===\nERROR: %@", r[@"window"], r[@"tab"], star, r[@"url"] ?: @"", r[@"error"]]];
                } else {
                    [sections addObject:[NSString stringWithFormat:@"=== %@:%@%@ %@ | %@ ===\n%@", r[@"window"], r[@"tab"], star, r[@"title"] ?: @"", r[@"url"] ?: @"", r[@"text"] ?: @""]];
                }
            }
            return [CmdResult ok:[sections componentsJoinedByString:@"\n\n"]];
        }
        return [CmdResult ok:jsonEncode(@{@"ok": @YES, @"count": @(results.count), @"tabs": results}, YES)];
    }

    if ([cmd isEqualToString:@"eval"]) {
        NSMutableSet *bools = [NSMutableSet set];
        NSMutableDictionary *vals = [NSMutableDictionary dictionary];
        NSString *argErr = nil;
        NSMutableArray *pos = parseCmdArgs(args, 1, [NSSet setWithArray:@[@"--activate"]],
            [NSSet setWithArray:@[@"--timeout"]], YES, bools, vals, nil, &argErr);
        if (!pos) return [CmdResult fail:argErr code:1];
        if (pos.count < 2) return [CmdResult fail:@"Usage: safari-ctl eval <target> <js|@file|-> [--activate] [--timeout SEC]" code:1];
        NSString *target = pos[0], *spec = pos[1];
        BOOL activate = [bools containsObject:@"--activate"];
        double timeout = vals[@"--timeout"] ? [vals[@"--timeout"] doubleValue] : 20.0;
        NSString *pErr = nil;
        NSString *js = resolvePayload(spec, cwd, stdinData, &pErr);
        if (!js) return [CmdResult fail:pErr code:1];
        NSString *err = nil; int code = 0;
        NSString *res = evalRawTarget(target, js, activate, timeout, NULL, NULL, &err, &code);
        if (!res) return [CmdResult fail:err code:code];
        return [CmdResult ok:res];
    }

    if ([cmd isEqualToString:@"wait"]) {
        NSMutableSet *bools = [NSMutableSet set];
        NSMutableDictionary *vals = [NSMutableDictionary dictionary];
        NSString *argErr = nil;
        NSMutableArray *pos = parseCmdArgs(args, 1, [NSSet set],
            [NSSet setWithArray:@[@"--timeout", @"--interval", @"--text", @"--selector"]], YES, bools, vals, nil, &argErr);
        if (!pos) return [CmdResult fail:argErr code:1];
        NSString *rawExpr = pos.count >= 2 ? pos[1] : nil;
        NSString *expr = buildWaitConditionExpr(rawExpr, vals[@"--text"], vals[@"--selector"]);
        if (pos.count < 1 || expr.length == 0) {
            return [CmdResult fail:@"Usage: safari-ctl wait <target> [js-expr] [--text STR] [--selector CSS] [--timeout 15] [--interval SEC]" code:1];
        }
        NSString *target = pos[0];
        double timeout = vals[@"--timeout"] ? [vals[@"--timeout"] doubleValue] : 15.0;
        double interval = vals[@"--interval"] ? [vals[@"--interval"] doubleValue] : 0;
        double absDeadline = nowMono() + (timeout > 0 ? timeout : 15.0);
        TabTarget waitTt;
        BOOL isFixed = parseFixedTarget(target, &waitTt);
        if (!isFixed && isInvalidFixedTarget(&waitTt)) return [CmdResult fail:invalidFixedTargetError(target) code:1];
        NSString *needleLower = isFixed ? nil : target.lowercaseString;

        // Speculative 1-AE fast path for cached/known needle tabs (eliminates 8ms pURL discovery AE!)
        if (!isFixed && needleLower.length > 0) {
            NSDictionary *spec = lookupSpeculativeTab(needleLower);
            if (spec) {
                int cw = [spec[@"win"] intValue], ct = [spec[@"tab"] intValue];
                NSString *cType = spec[@"matchType"] ?: @"url";
                NSString *cUrl = spec[@"url"] ?: @"";
                NSString *specVerify = buildTabVerifyExpr(needleLower, cType, cUrl, YES);
                NSString *missTok = uniqueSentinel(@"TAB_MISS");
                NSString *inner = [NSString stringWithFormat:@"(() => { const v = (%@); return JSON.stringify({ truthy: Boolean(v), value: v === undefined ? null : v }); })()", expr];
                NSString *probeJs = [NSString stringWithFormat:@"!(%@)?%@:(%@)", specVerify, jsonStringLiteral(missTok), inner];
                double rem = absDeadline - nowMono();
                if (rem > 0) {
                    NSString *pErr = nil; int pCode = 0; OSStatus pOs = noErr;
                    double t0 = nowMono();
                    NSString *raw = aeRunJSOnTabSyncEx(cw, ct, probeJs, NO, MIN(10.0, rem), &pErr, &pCode, &pOs);
                    if (raw && ![raw isEqualToString:missTok]) {
                        atomic_fetch_add(&gTabCacheHits, 1);
                        [gStateLock lock];
                        putTabCacheEntry(needleLower, spec);
                        [gStateLock unlock];
                        NSDictionary *parsed = jsonParse(raw);
                        if ([parsed isKindOfClass:[NSDictionary class]] && [parsed[@"truthy"] boolValue]) {
                            return [CmdResult ok:jsonEncode(@{
                                @"ok": @YES,
                                @"value": parsed[@"value"] ?: [NSNull null],
                                @"elapsedMs": @((long)((nowMono() - t0) * 1000.0)),
                                @"polls": @1,
                            }, YES)];
                        }
                        // Tab verified but condition not yet truthy - continue polling on verified (cw, ct) with ZERO pURL AE!
                        NSDictionary *res = waitExprOnTabDeadlineEx(cw, ct, specVerify, cUrl, needleLower, cType, expr, absDeadline, interval, nil, nil);
                        if (![res[@"ok"] boolValue]) return [CmdResult rawErr:jsonEncode(res, NO) code:2];
                        return [CmdResult ok:jsonEncode(res, YES)];
                    }
                    if (!raw && !isMissingTabAEError(pOs)) {
                        return [CmdResult fail:pErr code:pCode];
                    }
                    atomic_fetch_add(&gTabCacheMisses, 1);
                    invalidateTabCache();
                }
            }
        }

        int w = 1, t = 0, code = 0; NSString *err = nil, *verifyExpr = nil, *expectedUrl = nil, *matchType = nil;
        if (!resolveTargetVerifiedDeadlineEx(target, absDeadline, &w, &t, &verifyExpr, &expectedUrl, &matchType, &err, &code)) return [CmdResult fail:err code:code];
        NSDictionary *res = waitExprOnTabDeadlineEx(w, t, verifyExpr, expectedUrl, needleLower, matchType, expr, absDeadline, interval, nil, nil);
        if (![res[@"ok"] boolValue]) return [CmdResult rawErr:jsonEncode(res, NO) code:2];
        return [CmdResult ok:jsonEncode(res, YES)];
    }

    if ([cmd isEqualToString:@"navigate"]) {
        NSMutableSet *bools = [NSMutableSet set];
        NSMutableDictionary *vals = [NSMutableDictionary dictionary];
        NSString *argErr = nil;
        NSMutableArray *pos = parseCmdArgs(args, 1,
            [NSSet setWithArray:@[@"--wait", @"--activate", @"--snapshot", @"--compact", @"--diff", @"--interactive-only", @"--interactive"]],
            [NSSet setWithArray:@[@"--wait-expr", @"--wait-text", @"--wait-until", @"--wait-selector", @"--settle", @"--timeout", @"--max-text", @"--max", @"--max-refs"]], YES, bools, vals, nil, &argErr);
        if (!pos) return [CmdResult fail:argErr code:1];
        BOOL settleImmediate = NO; NSString *optErr = nil, *waitTextVal = nil;
        if (!parseSafariSettle(vals, &settleImmediate, &optErr) || !resolveSafariWaitText(vals, &waitTextVal, &optErr)) {
            return [CmdResult fail:optErr code:1];
        }
        if (pos.count < 2) return [CmdResult fail:@"Usage: safari-ctl navigate <target> <url> [--wait] [--wait-expr EXPR] [--wait-text|--wait-until STR] [--wait-selector CSS] [--settle immediate|adaptive] [--timeout 15] [--activate] [--snapshot [--compact] [--diff] [--interactive-only] [--max-text N] [--max-refs N]]" code:1];
        NSString *target = pos[0], *url = pos[1];
        BOOL activate = [bools containsObject:@"--activate"];
        BOOL wantSnapshot = [bools containsObject:@"--snapshot"];
        BOOL compact = [bools containsObject:@"--compact"];
        if (!wantSnapshot && (vals[@"--max-text"] || vals[@"--max"] || vals[@"--max-refs"] ||
                              [bools containsObject:@"--interactive-only"] || [bools containsObject:@"--interactive"] ||
                              compact || [bools containsObject:@"--diff"])) {
            return [CmdResult fail:@"--max-text, --max-refs, --interactive-only, --compact and --diff require --snapshot on navigate" code:1];
        }
        BOOL waitLoad = [bools containsObject:@"--wait"] || wantSnapshot;
        BOOL hasWaitUntil = (vals[@"--wait-until"] != nil);
        NSString *waitExpr = buildWaitConditionExpr(vals[@"--wait-expr"], waitTextVal, vals[@"--wait-selector"]);
        BOOL needAdaptiveSettle = wantSnapshot && !settleImmediate && !hasWaitUntil;
        double timeout = vals[@"--timeout"] ? [vals[@"--timeout"] doubleValue] : 15.0;
        double absDeadline = nowMono() + (timeout > 0 ? timeout : 15.0);

        int w = 1, t = 0, code = 0; NSString *err = nil, *verifyExpr = nil, *expectedUrl = nil;
        if (!resolveTargetVerifiedDeadlineEx(target, absDeadline, &w, &t, &verifyExpr, &expectedUrl, nil, &err, &code)) return [CmdResult fail:err code:code];

        // G1/C15: Resolve concrete active tab index BEFORE arming settle or setting nav token when waiting/snapshotting.
        if (wantSnapshot || waitLoad || waitExpr.length > 0) {
            if (t <= 0) {
                __block int curT = 0;
                dispatch_sync(gAEQueue, ^{ curT = aeGetCurrentTabIndexLocked(); });
                if (curT <= 0) return [CmdResult fail:@"Could not resolve the active tab" code:2];
                t = curT;
            }
            if (needAdaptiveSettle) {
                NSString *aErr = nil; int aCode = 0;
                (void)aeRunJSOnTabSync(w, t, settleArmJS(), NO, MIN(5.0, MAX(0.5, absDeadline - nowMono())), &aErr, &aCode);
            }
        }
        NSString *navTok = nil;
        BOOL navTokSet = NO;
        BOOL sameDocHash = NO;
        if (waitLoad || waitExpr.length > 0) {
            navTok = uniqueSentinel(@"NAV");
            NSString *tokErr = nil; int tokCode = 0;
            NSString *tokJs = buildNavTokenClassifyJS(navTok, url);
            NSString *tokRes = aeRunJSOnTabSync(w, t, tokJs, NO, MIN(3.0, MAX(0.5, absDeadline - nowMono())), &tokErr, &tokCode);
            if ([tokRes isEqualToString:@"same"]) { navTokSet = YES; sameDocHash = YES; }
            else if ([tokRes isEqualToString:@"new"]) { navTokSet = YES; sameDocHash = NO; }
        }

        int navLockFd = -1;
        if (activate) {
            NSString *lockErr = nil;
            navLockFd = acquireOsInputLock(&lockErr);
            if (navLockFd < 0) return [CmdResult fail:lockErr ?: @"Failed to acquire OS input lock for navigate" code:2];
        }
        __block BOOL ok = NO, tabMismatch = NO;
        __block NSString *nErr = nil, *prevUrl = expectedUrl ?: @"";
        __block int reportTab = t;
        dispatch_sync(gAEQueue, ^{
            double rem = absDeadline - nowMono();
            if (rem <= 0) { nErr = @"Deadline exceeded before navigate."; return; }
            if (reportTab <= 0) reportTab = aeGetCurrentTabIndexLocked();
            NSString *curU = aeGetTabPropLockedWithTimeout(w, t, 'pURL', MIN(5.0, rem));
            if (curU.length > 0) prevUrl = curU;
            if (verifyExpr.length > 0 && expectedUrl.length > 0 && ![curU isEqualToString:expectedUrl]) {
                tabMismatch = YES;
                return;
            }
            if (activate && !aeFocusTabLocked(w, t, &nErr)) return;
            rem = absDeadline - nowMono();
            if (rem <= 0) { nErr = @"Deadline exceeded before navigate."; return; }
            ok = aeSetTabURLLocked(w, t, url, MIN(10.0, rem), &nErr);
        });
        if (navLockFd >= 0) releaseOsInputLock(navLockFd);
        if (tabMismatch) {
            invalidateTabCache();
            return [CmdResult fail:@"Tab identity changed before navigate." code:2];
        }
        if (!ok) return [CmdResult fail:nErr ?: @"Navigate failed" code:3];
        invalidateTabCache();
        if (reportTab <= 0) reportTab = 1;

        NSString *finalUrl = url;
        if (waitLoad || waitExpr.length > 0) {
            BOOL expectChange = (prevUrl.length > 0 && ![canonicalizeBrowserUrl(url) isEqualToString:canonicalizeBrowserUrl(prevUrl)]);
            NSMutableArray<NSString *> *conds = [NSMutableArray array];
            if (!sameDocHash && navTokSet && navTok.length > 0) {
                [conds addObject:[NSString stringWithFormat:@"window.__sctlNavTok !== %@", jsonStringLiteral(navTok)]];
            } else if (expectChange) {
                [conds addObject:[NSString stringWithFormat:@"location.href !== %@", jsonStringLiteral(prevUrl)]];
            }
            // Only require readyState === 'complete' when no waitExpr was given, or when explicit --wait-until / --settle immediate opts out of adaptive settle.
            if (waitExpr.length == 0 || hasWaitUntil || settleImmediate) {
                [conds addObject:@"document.readyState === 'complete'"];
            }
            if (waitExpr.length > 0) {
                [conds addObject:[NSString stringWithFormat:@"Boolean(%@)", waitExpr]];
            }
            NSString *effExpr = (conds.count == 1) ? conds[0] : [NSString stringWithFormat:@"(%@)", [conds componentsJoinedByString:@" && "]];
            NSDictionary *vr = waitExprOnTabDeadlineEx(w, reportTab, nil, nil, nil, nil, effExpr, absDeadline, 0, nil, nil);
            __block NSString *committed = @"";
            dispatch_sync(gAEQueue, ^{ committed = aeGetTabPropLockedWithTimeout(w, reportTab, 'pURL', 2.0); });
            if (committed.length > 0) finalUrl = committed;
            if (![vr[@"ok"] boolValue]) {
                return [CmdResult rawErr:jsonEncode(@{
                    @"ok": @NO, @"window": @(w), @"tab": @(reportTab), @"url": finalUrl ?: @"",
                    @"timeout": vr[@"timeout"] ?: @YES, @"waitedMs": vr[@"elapsedMs"] ?: @0,
                }, NO) code:2];
            }
            NSMutableDictionary *resp = [@{
                @"ok": @YES, @"action": @"navigate", @"window": @(w), @"tab": @(reportTab),
                @"url": finalUrl ?: @"", @"waitedMs": vr[@"elapsedMs"] ?: @0,
            } mutableCopy];
            if (hasWaitUntil) resp[@"verified"] = @YES;
            if (wantSnapshot) {
                if (needAdaptiveSettle) {
                    // C1 + C2 + G1: wait for DOM/navigation settle after load before snapshotting (including same-URL refresh & post-load SPA renders).
                    NSString *settleCond = (!sameDocHash && navTokSet && navTok.length > 0)
                        ? [NSString stringWithFormat:@"(window.__sctlNavTok !== %@ && Boolean(%@))", jsonStringLiteral(navTok), settleExprJS()]
                        : (expectChange
                            ? [NSString stringWithFormat:@"(location.href !== %@ && Boolean(%@))", jsonStringLiteral(prevUrl), settleExprJS()]
                            : settleExprJS());
                    NSDictionary *sr = waitExprOnTabDeadlineEx(w, reportTab, nil, nil, nil, nil, settleCond, MIN(absDeadline, nowMono() + SETTLE_MAX_SEC), 0.008, nil, nil);
                    resp[@"settled"] = sr[@"ok"];
                    resp[@"settleMs"] = sr[@"elapsedMs"] ?: @0;
                } else {
                    resp[@"settled"] = @YES;
                    resp[@"settleMs"] = hasWaitUntil ? (vr[@"elapsedMs"] ?: @0) : @0;
                }
                NSString *sErr = nil; int sCode = 0;
                NSString *sRaw = evalRuntimeOnConcreteTab(w, reportTab, snapshotCallJS(vals, bools), NO, 10.0, &sErr, &sCode);
                NSDictionary *snap = sRaw ? jsonParse(sRaw) : nil;
                if ([snap isKindOfClass:[NSDictionary class]]) {
                    if (compact && [snap[@"compact"] isKindOfClass:[NSString class]]) {
                        NSString *ct = (NSString *)snap[@"compact"];
                        if (![resp[@"settled"] boolValue]) ct = [@"[unsettled]\n" stringByAppendingString:ct];
                        return [CmdResult ok:ct];
                    }
                    resp[@"snapshot"] = snap;
                } else {
                    resp[@"snapshot"] = [NSNull null];
                    resp[@"snapshotError"] = sErr ?: @"Invalid JSON from snapshot";
                }
            }
            return [CmdResult ok:jsonEncode(resp, YES)];
        }
        return [CmdResult ok:jsonEncode(@{@"ok": @YES, @"action": @"navigate", @"window": @(w), @"tab": @(reportTab), @"url": finalUrl ?: @""}, YES)];
    }

    if ([cmd isEqualToString:@"click"]) {
        NSMutableSet *bools = [NSMutableSet set];
        NSMutableDictionary *vals = [NSMutableDictionary dictionary];
        NSString *argErr = nil;
        NSMutableArray *pos = parseCmdArgs(args, 1,
            [NSSet setWithArray:@[@"--css", @"--text", @"--literal", @"--strict", @"--heal", @"--double", @"--allow-submit", @"--activate",
                                  @"--snapshot", @"--compact", @"--diff", @"--interactive-only", @"--interactive"]],
            [NSSet setWithArray:@[@"--wait-expr", @"--wait-text", @"--wait-until", @"--wait-selector", @"--settle", @"--timeout",
                                  @"--max-text", @"--max", @"--max-refs"]], YES, bools, vals, nil, &argErr);
        if (!pos) return [CmdResult fail:argErr code:1];
        BOOL settleImmediate = NO; NSString *optErr = nil, *waitTextVal = nil;
        if (!parseSafariSettle(vals, &settleImmediate, &optErr) || !resolveSafariWaitText(vals, &waitTextVal, &optErr)) {
            return [CmdResult fail:optErr code:1];
        }
        BOOL wantSnapshot = [bools containsObject:@"--snapshot"];
        BOOL compact = [bools containsObject:@"--compact"];
        if (!wantSnapshot && (vals[@"--max-text"] || vals[@"--max"] || vals[@"--max-refs"] ||
                              [bools containsObject:@"--interactive-only"] || [bools containsObject:@"--interactive"] ||
                              compact || [bools containsObject:@"--diff"])) {
            return [CmdResult fail:@"--max-text, --max-refs, --interactive-only, --compact and --diff require --snapshot on click" code:1];
        }
        if (pos.count < 2) return [CmdResult fail:@"Usage: safari-ctl click <target> <@eN|text-regex|css> [--css] [--literal|--text] [--strict] [--double] [--allow-submit] [--activate] [--wait-expr EXPR] [--wait-text|--wait-until STR] [--wait-selector CSS] [--settle immediate|adaptive] [--timeout 10] [--snapshot [--compact] [--diff] [--max-text N] [--max-refs N] [--interactive-only]]" code:1];
        NSString *target = pos[0], *query = pos[1];
        BOOL isCss = [bools containsObject:@"--css"];
        BOOL literalText = [bools containsObject:@"--text"] || [bools containsObject:@"--literal"];
        BOOL strict = [bools containsObject:@"--strict"];
        BOOL heal = [bools containsObject:@"--heal"];
        BOOL isDouble = [bools containsObject:@"--double"];
        BOOL allowSubmit = [bools containsObject:@"--allow-submit"];
        BOOL activate = [bools containsObject:@"--activate"];
        NSString *waitExpr = buildWaitConditionExpr(vals[@"--wait-expr"], waitTextVal, vals[@"--wait-selector"]);
        double waitTimeout = vals[@"--timeout"] ? [vals[@"--timeout"] doubleValue] : 10.0;
        NSString *call = [NSString stringWithFormat:@"window.__sctl.click(%@, %@, %@, \"\", false, %@)",
            jsonStringLiteral(query), isCss ? @"true" : @"false", allowSubmit ? @"true" : @"false",
            jsonEncode(@{@"literalText": @(literalText), @"strict": @(strict), @"heal": @(heal), @"doubleClick": @(isDouble)}, NO)];
        BOOL needSettle = wantSnapshot && !settleImmediate && waitExpr.length == 0;
        if (needSettle) {
            call = [NSString stringWithFormat:@"(()=>{%@return %@;})()", settleArmJS(), call];
        }
        // Follow-up reads must stay on the clicked tab even if another tab becomes active meanwhile.
        // Taking the snapshot in a second AppleEvent also allows WebKit microtasks (React/Vue/queueMicrotask) to flush.
        TabTarget at;
        BOOL followUp = wantSnapshot || waitExpr.length > 0;
        if (followUp && parseFixedTarget(target, &at) && at.tab <= 0) {
            __block int idx = 0;
            dispatch_sync(gAEQueue, ^{ idx = aeGetCurrentTabIndexLocked(); });
            if (idx <= 0) return [CmdResult fail:@"Could not resolve the active tab" code:2];
            target = [NSString stringWithFormat:@"%d:%d", at.win, idx];
        }
        int cw = 1, ct = 0, code = 0; NSString *err = nil;
        NSString *raw = evalRuntimeTarget(target, call, activate, YES, 20.0, &cw, &ct, &err, &code);
        if (!raw) return [CmdResult fail:err code:code];
        id parsedObj = jsonParse(raw);
        if (![parsedObj isKindOfClass:[NSDictionary class]]) return [CmdResult fail:@"Invalid JSON from click" code:3];
        NSMutableDictionary *parsed = [parsedObj mutableCopy];
        if (followUp) { parsed[@"window"] = @(cw); parsed[@"tab"] = @(ct); }
        if (![parsed[@"ok"] boolValue]) {
            int rc = ([parsed[@"blocked"] boolValue] || [parsed[@"ambiguous"] boolValue]) ? 4 : 3;
            return [CmdResult rawErr:jsonEncode(parsed, NO) code:rc];
        }
        if (waitExpr.length > 0) {
            double dl = nowMono() + (waitTimeout > 0 ? waitTimeout : 10.0);
            NSDictionary *vr = waitExprOnTabDeadlineEx(cw, ct, nil, nil, nil, nil, waitExpr, dl, 0, nil, nil);
            parsed[@"verified"] = vr[@"ok"];
            parsed[@"settled"] = vr[@"ok"];
            parsed[@"waitedMs"] = vr[@"elapsedMs"] ?: @0;
            parsed[@"settleMs"] = vr[@"elapsedMs"] ?: @0;
            if (![vr[@"ok"] boolValue]) {
                parsed[@"ok"] = @NO;
                parsed[@"timeout"] = @YES;
                return [CmdResult rawErr:jsonEncode(parsed, NO) code:2];
            }
        }
        if (needSettle) {
            NSDictionary *sr = waitExprOnTabDeadlineEx(cw, ct, nil, nil, nil, nil, settleExprJS(), nowMono() + SETTLE_MAX_SEC, 0.008, nil, nil);
            parsed[@"settled"] = sr[@"ok"];
            parsed[@"settleMs"] = sr[@"elapsedMs"] ?: @0;
        } else if (wantSnapshot && waitExpr.length == 0) {
            parsed[@"settled"] = @YES;
            parsed[@"settleMs"] = @0;
        }
        if (wantSnapshot) {
            // The click already happened, so a failed snapshot is reported next to it instead of failing the command.
            NSString *sErr = nil; int sCode = 0;
            NSString *sRaw = evalRuntimeOnConcreteTab(cw, ct, snapshotCallJS(vals, bools), NO, 10.0, &sErr, &sCode);
            NSDictionary *snap = sRaw ? jsonParse(sRaw) : nil;
            if ([snap isKindOfClass:[NSDictionary class]]) {
                if (compact && [snap[@"compact"] isKindOfClass:[NSString class]]) {
                    NSString *un = (needSettle && ![parsed[@"settled"] boolValue]) ? @" [unsettled]" : @"";
                    return [CmdResult ok:[NSString stringWithFormat:@"clicked:%@%@\n%@", parsed[@"clicked"] ?: @"", un, snap[@"compact"]]];
                }
                parsed[@"snapshot"] = snap;
            } else {
                parsed[@"snapshot"] = [NSNull null];
                parsed[@"snapshotError"] = sErr ?: @"Invalid JSON from snapshot";
            }
        }
        return [CmdResult ok:jsonEncode(parsed, YES)];
    }

    if ([cmd isEqualToString:@"fill"]) {
        NSMutableSet *bools = [NSMutableSet set];
        NSMutableDictionary *vals = [NSMutableDictionary dictionary];
        NSMutableDictionary *multi = [NSMutableDictionary dictionary];
        NSString *argErr = nil;
        NSMutableArray *pos = parseCmdArgs(args, 1,
            [NSSet setWithArray:@[@"--activate", @"--css", @"--allow-submit", @"--snapshot", @"--compact", @"--diff", @"--interactive-only", @"--interactive"]],
            [NSSet setWithArray:@[@"--json", @"--set", @"--file", @"--check", @"--click", @"--settle", @"--wait-until", @"--wait-text", @"--timeout", @"--max-text", @"--max", @"--max-refs"]], YES, bools, vals, multi, &argErr);
        if (!pos) return [CmdResult fail:argErr code:1];
        BOOL settleImmediate = NO; NSString *optErr = nil, *waitTextVal = nil;
        if (!parseSafariSettle(vals, &settleImmediate, &optErr) || !resolveSafariWaitText(vals, &waitTextVal, &optErr)) {
            return [CmdResult fail:optErr code:1];
        }
        NSString *waitExpr = buildWaitConditionExpr(nil, waitTextVal, nil);
        double waitTimeout = vals[@"--timeout"] ? [vals[@"--timeout"] doubleValue] : 10.0;
        if (pos.count < 1 || pos.count == 2 || pos.count > 3) {
            return [CmdResult fail:@"Usage: safari-ctl fill <target> [<key|@eN|css> <value>] [--json FILE] [--set K=V ...] [--file K=PATH ...] [--check K ...] [--click QUERY [--css] [--allow-submit]] [--settle immediate|adaptive] [--wait-until|--wait-text STR] [--timeout 10] [--snapshot [--compact] [--diff] [--interactive-only] [--max-text N] [--max-refs N]] [--activate]" code:1];
        }
        NSString *target = pos[0];
        NSMutableDictionary *values = [NSMutableDictionary dictionary];
        NSMutableDictionary *files = [NSMutableDictionary dictionary];
        NSMutableArray *checks = [NSMutableArray array];
        BOOL activate = [bools containsObject:@"--activate"];
        NSString *clickQuery = vals[@"--click"] ?: @"";
        BOOL clickCss = [bools containsObject:@"--css"];
        BOOL allowSubmit = [bools containsObject:@"--allow-submit"];
        BOOL wantSnapshot = [bools containsObject:@"--snapshot"];
        BOOL compact = [bools containsObject:@"--compact"];
        if (!wantSnapshot && (vals[@"--max-text"] || vals[@"--max"] || vals[@"--max-refs"] ||
                              [bools containsObject:@"--interactive-only"] || [bools containsObject:@"--interactive"] ||
                              compact || [bools containsObject:@"--diff"])) {
            return [CmdResult fail:@"--max-text, --max-refs, --interactive-only, --compact and --diff require --snapshot on fill" code:1];
        }
        if (pos.count == 3) {
            NSString *pk = pos[1], *pv = pos[2];
            if ([pv hasPrefix:@"@"] && [pv rangeOfString:@"^@e\\d+$" options:NSRegularExpressionSearch].location == NSNotFound) {
                NSString *fErr = nil;
                NSString *txt = readFileText([pv substringFromIndex:1], cwd, &fErr);
                if (!txt) return [CmdResult fail:fErr code:1];
                pv = [txt stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            }
            values[pk] = pv;
        }
        for (NSString *jf in (multi[@"--json"] ?: @[])) {
            NSString *fErr = nil;
            NSString *txt = readFileText(jf, cwd, &fErr);
            if (!txt) return [CmdResult fail:fErr code:1];
            id obj = jsonParse(txt);
            if (![obj isKindOfClass:[NSDictionary class]]) {
                return [CmdResult fail:[NSString stringWithFormat:@"--json file '%@' must contain a valid JSON object.", jf] code:1];
            }
            [values addEntriesFromDictionary:(NSDictionary *)obj];
        }
        for (NSString *pair in (multi[@"--set"] ?: @[])) {
            NSString *k = nil, *v = nil;
            if (!splitKeyValuePair(pair, &k, &v)) {
                return [CmdResult fail:[NSString stringWithFormat:@"Expected KEY=VALUE, got: %@", pair] code:1];
            }
            if ([v hasPrefix:@"@"] && [v rangeOfString:@"^@e\\d+$" options:NSRegularExpressionSearch].location == NSNotFound) {
                NSString *fErr = nil;
                NSString *txt = readFileText([v substringFromIndex:1], cwd, &fErr);
                if (!txt) return [CmdResult fail:fErr code:1];
                v = [txt stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            }
            values[k] = v;
        }
        for (NSString *pair in (multi[@"--file"] ?: @[])) {
            NSString *k = nil, *p = nil;
            if (!splitKeyValuePair(pair, &k, &p)) {
                return [CmdResult fail:[NSString stringWithFormat:@"Expected KEY=PATH, got: %@", pair] code:1];
            }
            NSString *fErr = nil;
            NSDictionary *fi = readFileBase64(p, cwd, &fErr);
            if (!fi) return [CmdResult fail:fErr code:1];
            files[k] = fi;
        }
        [checks addObjectsFromArray:(multi[@"--check"] ?: @[])];
        if (values.count == 0 && files.count == 0 && checks.count == 0) {
            return [CmdResult fail:@"safari-ctl fill requires at least one field (<key> <value>, --set K=V, --json FILE, --file K=PATH, or --check K)." code:1];
        }
        if (clickQuery.length > 0 || wantSnapshot || waitExpr.length > 0) {
            // Compound fill [+ click] [+ wait-until / settle + snapshot] path
            BOOL needSettle = wantSnapshot && !settleImmediate && waitExpr.length == 0;
            BOOL followUp = wantSnapshot || waitExpr.length > 0;
            TabTarget ft;
            if (followUp && parseFixedTarget(target, &ft) && ft.tab <= 0) {
                __block int idx = 0;
                dispatch_sync(gAEQueue, ^{ idx = aeGetCurrentTabIndexLocked(); });
                if (idx <= 0) return [CmdResult fail:@"Could not resolve the active tab" code:2];
                target = [NSString stringWithFormat:@"%d:%d", ft.win, idx];
            }
            NSString *fillExpr = [NSString stringWithFormat:@"window.__sctl.fill(%@, %@, %@, %@)",
                jsonEncode(values, NO), jsonEncode(files, NO), jsonEncode(checks, NO), allowSubmit ? @"true" : @"false"];
            NSString *arm = needSettle ? settleArmJS() : @"";
            NSString *compoundCall;
            if (clickQuery.length > 0) {
                NSString *clickExpr = [NSString stringWithFormat:@"window.__sctl.click(%@, %@, %@, \"\", false, {})",
                    jsonStringLiteral(clickQuery), clickCss ? @"true" : @"false", allowSubmit ? @"true" : @"false"];
                compoundCall = [NSString stringWithFormat:
                    @"(()=>{%@const ss=window.__sctl.safeStringify||JSON.stringify;const f=JSON.parse(%@);if(!f.ok)return ss(f);const uv=Object.values(f.filled||{}).some(x=>x&&x.verified===false)||Object.values(f.checked||{}).some(x=>x&&x.verified===false);if(uv){f.ok=false;f.error='UNVERIFIED_ASYNC_CHECK';return ss(f);}const c=JSON.parse(%@);f.click=c;if(!c.ok){f.ok=false;if(c.blocked)f.blocked=true;if(c.reason)f.reason=c.reason;}return ss(f);})()",
                    arm, fillExpr, clickExpr];
            } else {
                compoundCall = [NSString stringWithFormat:@"(()=>{%@return %@;})()", arm, fillExpr];
            }
            int fw = 1, ftTab = 0, fcode = 0; NSString *ferr = nil;
            NSString *raw = evalRuntimeTarget(target, compoundCall, activate, YES, 20.0, &fw, &ftTab, &ferr, &fcode);
            if (!raw) return [CmdResult fail:ferr code:fcode];
            id parsedObj = jsonParse(raw);
            if (![parsedObj isKindOfClass:[NSDictionary class]]) return [CmdResult fail:@"Invalid JSON from fill" code:3];
            NSMutableDictionary *parsed = [parsedObj mutableCopy];
            if (![parsed[@"ok"] boolValue]) {
                int rc = [parsed[@"blocked"] boolValue] ? 4 : 3;
                return [CmdResult rawErr:jsonEncode(parsed, NO) code:rc];
            }
            if (waitExpr.length > 0) {
                double dl = nowMono() + (waitTimeout > 0 ? waitTimeout : 10.0);
                NSDictionary *vr = waitExprOnTabDeadlineEx(fw, ftTab, nil, nil, nil, nil, waitExpr, dl, 0, nil, nil);
                parsed[@"verified"] = vr[@"ok"];
                parsed[@"settled"] = vr[@"ok"];
                parsed[@"waitedMs"] = vr[@"elapsedMs"] ?: @0;
                parsed[@"settleMs"] = vr[@"elapsedMs"] ?: @0;
                if (![vr[@"ok"] boolValue]) {
                    parsed[@"ok"] = @NO;
                    parsed[@"timeout"] = @YES;
                    return [CmdResult rawErr:jsonEncode(parsed, NO) code:2];
                }
            }
            if (wantSnapshot) {
                if (needSettle) {
                    NSDictionary *sr = waitExprOnTabDeadlineEx(fw, ftTab, nil, nil, nil, nil, settleExprJS(), nowMono() + SETTLE_MAX_SEC, 0.008, nil, nil);
                    parsed[@"settled"] = sr[@"ok"];
                    parsed[@"settleMs"] = sr[@"elapsedMs"] ?: @0;
                } else if (waitExpr.length == 0) {
                    parsed[@"settled"] = @YES;
                    parsed[@"settleMs"] = @0;
                }
                NSString *sErr = nil; int sCode = 0;
                NSString *sRaw = evalRuntimeOnConcreteTab(fw, ftTab, snapshotCallJS(vals, bools), NO, 10.0, &sErr, &sCode);
                NSDictionary *snap = sRaw ? jsonParse(sRaw) : nil;
                if ([snap isKindOfClass:[NSDictionary class]]) parsed[@"snapshot"] = snap;
                else { parsed[@"snapshot"] = [NSNull null]; parsed[@"snapshotError"] = sErr ?: @"Invalid JSON from snapshot"; }
            }
            if (wantSnapshot && compact && [parsed[@"snapshot"] isKindOfClass:[NSDictionary class]] && [parsed[@"snapshot"][@"compact"] isKindOfClass:[NSString class]]) {
                NSString *ct = (NSString *)parsed[@"snapshot"][@"compact"];
                NSMutableArray<NSString *> *tags = [NSMutableArray array];
                if (![parsed[@"settled"] boolValue]) [tags addObject:@"[unsettled]"];
                if (fillResultHasUnverified(parsed)) [tags addObject:@"[unverified-async-check]"];
                if (tags.count > 0) ct = [NSString stringWithFormat:@"%@\n%@", [tags componentsJoinedByString:@" "], ct];
                return [CmdResult ok:ct];
            }
            return [CmdResult ok:jsonEncode(parsed, YES)];
        }
        NSString *call = [NSString stringWithFormat:@"window.__sctl.fill(%@, %@, %@, %@)",
            jsonEncode(values, NO), jsonEncode(files, NO), jsonEncode(checks, NO), allowSubmit ? @"true" : @"false"];
        NSString *err = nil; int code = 0;
        NSString *raw = evalRuntimeTarget(target, call, activate, YES, 20.0, NULL, NULL, &err, &code);
        if (!raw) return [CmdResult fail:err code:code];
        NSDictionary *parsed = jsonParse(raw);
        if (![parsed isKindOfClass:[NSDictionary class]]) return [CmdResult fail:@"Invalid JSON from fill" code:3];
        if (![parsed[@"ok"] boolValue]) {
            int rc = [parsed[@"blocked"] boolValue] ? 4 : 3;
            return [CmdResult rawErr:jsonEncode(parsed, NO) code:rc];
        }
        return [CmdResult ok:jsonEncode(parsed, YES)];
    }

    if ([cmd isEqualToString:@"select"]) {
        NSMutableSet *bools = [NSMutableSet set];
        NSString *argErr = nil;
        NSMutableArray *pos = parseCmdArgs(args, 1,
            [NSSet setWithArray:@[@"--css", @"--allow-submit", @"--activate"]], [NSSet set], YES, bools, nil, nil, &argErr);
        if (!pos) return [CmdResult fail:argErr code:1];
        if (pos.count < 3) return [CmdResult fail:@"Usage: safari-ctl select <target> <@eN|key|css> <value-or-label> [--css] [--allow-submit] [--activate]" code:1];
        NSString *target = pos[0], *control = pos[1], *val = pos[2];
        BOOL isCss = [bools containsObject:@"--css"];
        BOOL allowSubmit = [bools containsObject:@"--allow-submit"];
        BOOL activate = [bools containsObject:@"--activate"];
        // Speculative 1-AE attempt #1 via evalRuntimeTarget (uses gTabCache/gKnownTabs + 1-AE cold boot!)
        NSString *call = [NSString stringWithFormat:@"window.__sctl.select(%@, %@, %@, %@)",
            jsonStringLiteral(control), isCss ? @"true" : @"false", jsonStringLiteral(val), allowSubmit ? @"true" : @"false"];
        int w = 1, t = 0, code = 0; NSString *err = nil;
        double now = nowMono();
        NSString *raw = evalRuntimeTarget(target, call, activate, YES, 15.0, &w, &t, &err, &code);
        if (!raw) return [CmdResult fail:err code:code];
        id parsedObj = jsonParse(raw);
        if (![parsedObj isKindOfClass:[NSDictionary class]]) return [CmdResult fail:@"Invalid JSON from select" code:3];
        NSMutableDictionary *parsed = [parsedObj mutableCopy];
        if (![parsed[@"ok"] boolValue] && isStrictJsonTrue(parsed[@"pending"])) {
            // Async SPA combobox: poll pickOption off gAEQueue with per-invocation comboToken
            NSString *comboTok = [parsed[@"comboToken"] isKindOfClass:[NSString class]] ? parsed[@"comboToken"] : @"";
            TabTarget stt;
            NSString *verifyExpr = nil;
            if (!parseFixedTarget(target, &stt)) {
                NSDictionary *c = lookupSpeculativeTab(target.lowercaseString);
                if (c) verifyExpr = buildTabVerifyExpr(target.lowercaseString, c[@"matchType"] ?: @"url", c[@"url"] ?: @"", YES);
            }
            NSString *pollCall = [NSString stringWithFormat:@"window.__sctl.pickOption(%@, %@, %@, %@)",
                jsonStringLiteral(control), jsonStringLiteral(val), allowSubmit ? @"true" : @"false", jsonStringLiteral(comboTok)];
            double effPollDl = now + 0.6;
            int attempt = 0;
            while (1) {
                double rem = effPollDl - nowMono();
                if (rem <= 0) break;
                double sleepSec = MIN(rem, MIN(0.08, 0.02 * pow(2.0, MIN(attempt, 2))));
                if (sleepSec > 0) usleep((useconds_t)(sleepSec * 1e6));
                double remCall = effPollDl - nowMono();
                if (remCall <= 0) break;
                attempt++;
                NSString *pErr = nil; int pCode = 0;
                NSString *r2 = evalRuntimeOnVerifiedTab(w, t, verifyExpr, pollCall, NO, MIN(10.0, remCall), &pErr, &pCode);
                if (!r2) return [CmdResult fail:pErr ?: @"AppleEvent failed during select option poll" code:pCode > 0 ? pCode : 3];
                id p2Obj = jsonParse(r2);
                if (![p2Obj isKindOfClass:[NSDictionary class]]) return [CmdResult fail:@"Invalid JSON from pickOption poll" code:3];
                parsed = [p2Obj mutableCopy];
                if ([parsed[@"ok"] boolValue] || [parsed[@"blocked"] boolValue] || !isStrictJsonTrue(parsed[@"pending"])) {
                    parsed[@"waitedPolls"] = @(attempt);
                    break;
                }
            }
        }
        [parsed removeObjectForKey:@"pending"];
        [parsed removeObjectForKey:@"comboToken"];
        if (![parsed[@"ok"] boolValue]) {
            int rc = [parsed[@"blocked"] boolValue] ? 4 : 3;
            return [CmdResult rawErr:jsonEncode(parsed, NO) code:rc];
        }
        return [CmdResult ok:jsonEncode(parsed, YES)];
    }

    if ([cmd isEqualToString:@"press"]) {
        NSMutableSet *bools = [NSMutableSet set];
        NSMutableDictionary *vals = [NSMutableDictionary dictionary];
        NSString *argErr = nil;
        NSMutableArray *pos = parseCmdArgs(args, 1,
            [NSSet setWithArray:@[@"--meta", @"--ctrl", @"--alt", @"--shift", @"--allow-submit", @"--activate"]],
            [NSSet setWithArray:@[@"--selector"]], YES, bools, vals, nil, &argErr);
        if (!pos) return [CmdResult fail:argErr code:1];
        if (pos.count < 2) return [CmdResult fail:@"Usage: safari-ctl press <target> <key> [--selector @eN|CSS] [--meta] [--ctrl] [--alt] [--shift] [--allow-submit] [--activate]" code:1];
        NSString *target = pos[0], *key = pos[1], *selector = vals[@"--selector"] ?: @"";
        NSDictionary *mods = @{
            @"meta": @([bools containsObject:@"--meta"]),
            @"ctrl": @([bools containsObject:@"--ctrl"]),
            @"alt": @([bools containsObject:@"--alt"]),
            @"shift": @([bools containsObject:@"--shift"]),
        };
        BOOL allowSubmit = [bools containsObject:@"--allow-submit"];
        BOOL activate = [bools containsObject:@"--activate"];
        NSString *call = [NSString stringWithFormat:@"window.__sctl.press(%@, %@, %@, %@)",
            jsonStringLiteral(key), jsonStringLiteral(selector), jsonEncode(mods, NO), allowSubmit ? @"true" : @"false"];
        NSString *err = nil; int code = 0;
        NSString *raw = evalRuntimeTarget(target, call, activate, YES, 20.0, NULL, NULL, &err, &code);
        if (!raw) return [CmdResult fail:err code:code];
        NSDictionary *parsed = jsonParse(raw);
        if (![parsed isKindOfClass:[NSDictionary class]]) return [CmdResult fail:@"Invalid JSON from press" code:3];
        if (![parsed[@"ok"] boolValue]) return [CmdResult rawErr:jsonEncode(parsed, NO) code:[parsed[@"blocked"] boolValue] ? 4 : 3];
        return [CmdResult ok:jsonEncode(parsed, YES)];
    }

    if ([cmd isEqualToString:@"obstacles"]) {
        NSMutableSet *bools = [NSMutableSet set];
        NSMutableDictionary *vals = [NSMutableDictionary dictionary];
        NSString *argErr = nil;
        NSMutableArray *pos = parseCmdArgs(args, 1, [NSSet set], [NSSet set], YES, bools, vals, nil, &argErr);
        if (!pos) return [CmdResult fail:argErr code:1];
        if (pos.count > 1) return [CmdResult fail:@"Usage: safari-ctl obstacles [target]" code:1];
        NSString *target = pos.count >= 1 ? pos[0] : @"active";
        NSString *err = nil; int code = 0;
        NSString *raw = evalRuntimeTarget(target, @"window.__sctl.obstacles()", NO, NO, 15.0, NULL, NULL, &err, &code);
        if (!raw) return [CmdResult fail:err code:code];
        return [CmdResult ok:raw];
    }

    if ([cmd isEqualToString:@"dismiss"]) {
        NSMutableSet *bools = [NSMutableSet set];
        NSMutableDictionary *vals = [NSMutableDictionary dictionary];
        NSString *argErr = nil;
        NSMutableArray *pos = parseCmdArgs(args, 1, [NSSet setWithArray:@[@"--allow-submit", @"--activate"]], [NSSet set], YES, bools, vals, nil, &argErr);
        if (!pos) return [CmdResult fail:argErr code:1];
        if (pos.count > 1) return [CmdResult fail:@"Usage: safari-ctl dismiss [target] [--allow-submit] [--activate]" code:1];
        NSString *target = pos.count >= 1 ? pos[0] : @"active";
        BOOL allowSubmit = [bools containsObject:@"--allow-submit"];
        BOOL activate = [bools containsObject:@"--activate"];
        NSString *call = [NSString stringWithFormat:@"window.__sctl.dismiss(%@)", jsonEncode(@{@"allowSubmit": @(allowSubmit)}, NO)];
        // G32: Resolve active target to a concrete W:T before the first call so dismissStatus() polling stays pinned even if active tab changes.
        TabTarget dat;
        if (parseFixedTarget(target, &dat) && dat.tab <= 0) {
            __block int idx = 0;
            dispatch_sync(gAEQueue, ^{ idx = aeGetCurrentTabIndexLocked(); });
            if (idx <= 0) return [CmdResult fail:@"Could not resolve the active tab" code:2];
            target = [NSString stringWithFormat:@"%d:%d", dat.win, idx];
        }
        int cw = 1, ct = 0;
        NSString *err = nil; int code = 0;
        NSString *raw = evalRuntimeTarget(target, call, activate, YES, 15.0, &cw, &ct, &err, &code);
        if (!raw) return [CmdResult fail:err code:code];
        NSDictionary *parsed = jsonParse(raw);
        if (![parsed isKindOfClass:[NSDictionary class]]) return [CmdResult fail:@"Invalid JSON from dismiss" code:3];
        if (![parsed[@"ok"] boolValue]) {
            int ec = ([parsed[@"blocked"] boolValue] || [parsed[@"ambiguous"] boolValue]) ? 4 : 3;
            return [CmdResult rawErr:jsonEncode(parsed, NO) code:ec];
        }
        // C9/C21/G24/N3: Poll the same pinned tab via dismissStatus() (up to 250ms) so async unmounts & stacked modals report accurately.
        if (![parsed[@"dismissed"] boolValue] && [parsed[@"method"] isKindOfClass:[NSString class]]) {
            NSString *pinnedTarget = (ct > 0) ? [NSString stringWithFormat:@"%d:%d", cw, ct] : target;
            NSMutableDictionary *mut = [parsed mutableCopy];
            double pollDl = nowMono() + 0.25;
            while (nowMono() < pollDl) {
                usleep(20000);
                NSString *oErr = nil; int oCode = 0;
                NSString *oRaw = evalRuntimeTarget(pinnedTarget, @"window.__sctl.dismissStatus()", NO, NO, 2.0, NULL, NULL, &oErr, &oCode);
                if (!oRaw) break;
                NSDictionary *oParsed = jsonParse(oRaw);
                if ([oParsed isKindOfClass:[NSDictionary class]]) {
                    if (oParsed[@"remainingObstacles"] != nil) mut[@"remainingObstacles"] = oParsed[@"remainingObstacles"];
                    if ([oParsed[@"dismissed"] boolValue]) {
                        mut[@"dismissed"] = @YES;
                        break;
                    }
                }
            }
            parsed = mut;
        }
        return [CmdResult ok:jsonEncode(parsed, YES)];
    }

    if ([cmd isEqualToString:@"scroll"]) {
        NSMutableSet *bools = [NSMutableSet set];
        NSMutableDictionary *vals = [NSMutableDictionary dictionary];
        NSString *argErr = nil;
        NSMutableArray *pos = parseCmdArgs(args, 1, [NSSet set], [NSSet setWithArray:@[@"--px"]], YES, bools, vals, nil, &argErr);
        if (!pos) return [CmdResult fail:argErr code:1];
        if (pos.count < 1) return [CmdResult fail:@"Usage: safari-ctl scroll <target> <up|down|top|bottom|@eN|css:SEL> [--px 600]" code:1];
        NSString *target = pos[0];
        NSString *dir = pos.count >= 2 ? pos[1] : @"down";
        NSInteger px = vals[@"--px"] ? [vals[@"--px"] integerValue] : 600;
        NSString *call = [NSString stringWithFormat:@"window.__sctl.scroll(%@, %ld)", jsonStringLiteral(dir), (long)px];
        NSString *err = nil; int code = 0;
        NSString *raw = evalRuntimeTarget(target, call, NO, YES, 20.0, NULL, NULL, &err, &code);
        if (!raw) return [CmdResult fail:err code:code];
        NSDictionary *parsed = jsonParse(raw);
        if (![parsed isKindOfClass:[NSDictionary class]]) return [CmdResult fail:@"Invalid JSON from scroll" code:3];
        if (![parsed[@"ok"] boolValue]) return [CmdResult rawErr:jsonEncode(parsed, NO) code:3];
        return [CmdResult ok:jsonEncode(parsed, YES)];
    }

    if ([cmd isEqualToString:@"upload"]) {
        NSMutableSet *bools = [NSMutableSet set];
        NSMutableDictionary *vals = [NSMutableDictionary dictionary];
        NSString *argErr = nil;
        NSMutableArray *pos = parseCmdArgs(args, 1, [NSSet setWithArray:@[@"--activate"]],
            [NSSet setWithArray:@[@"--selector"]], YES, bools, vals, nil, &argErr);
        if (!pos) return [CmdResult fail:argErr code:1];
        if (pos.count < 2) return [CmdResult fail:@"Usage: safari-ctl upload <target> <file-path> [--selector @eN|CSS] [--activate]" code:1];
        NSString *target = pos[0], *filePath = pos[1], *selector = vals[@"--selector"] ?: @"input[type=\"file\"]";
        BOOL activate = [bools containsObject:@"--activate"];
        NSString *fErr = nil;
        NSDictionary *fi = readFileBase64(filePath, cwd, &fErr);
        if (!fi) return [CmdResult fail:fErr code:1];
        NSString *call = [NSString stringWithFormat:@"window.__sctl.upload(%@, %@)", jsonStringLiteral(selector), jsonEncode(fi, NO)];
        NSString *err = nil; int code = 0;
        NSString *raw = evalRuntimeTarget(target, call, activate, YES, 20.0, NULL, NULL, &err, &code);
        if (!raw) return [CmdResult fail:err code:code];
        NSDictionary *parsed = jsonParse(raw);
        if (![parsed isKindOfClass:[NSDictionary class]]) return [CmdResult fail:@"Invalid JSON from upload" code:3];
        if (![parsed[@"ok"] boolValue]) return [CmdResult rawErr:jsonEncode(parsed, NO) code:3];
        return [CmdResult ok:jsonEncode(parsed, YES)];
    }

    if ([cmd isEqualToString:@"batch"]) {
        NSMutableSet *bools = [NSMutableSet set];
        NSMutableDictionary *vals = [NSMutableDictionary dictionary];
        NSString *argErr = nil;
        NSMutableArray *pos = parseCmdArgs(args, 1,
            [NSSet setWithArray:@[@"--allow-submit", @"--activate", @"--snapshot", @"--compact", @"--diff", @"--interactive-only", @"--interactive"]],
            [NSSet setWithArray:@[@"--timeout", @"--settle", @"--wait-until", @"--wait-text", @"--max-text", @"--max", @"--max-refs"]], YES, bools, vals, nil, &argErr);
        if (!pos) return [CmdResult fail:argErr code:1];
        BOOL settleImmediate = NO; NSString *optErr = nil, *waitTextVal = nil;
        if (!parseSafariSettle(vals, &settleImmediate, &optErr) || !resolveSafariWaitText(vals, &waitTextVal, &optErr)) {
            return [CmdResult fail:optErr code:1];
        }
        NSString *waitExpr = buildWaitConditionExpr(nil, waitTextVal, nil);
        if (pos.count < 2) return [CmdResult fail:@"Usage: safari-ctl batch <target> <json|@file|-> [--allow-submit] [--activate] [--settle immediate|adaptive] [--wait-until|--wait-text STR] [--timeout SEC] [--snapshot [--compact] [--diff] [--interactive-only] [--max-text N] [--max-refs N]]" code:1];
        NSString *target = pos[0], *spec = pos[1];
        BOOL allowSubmit = [bools containsObject:@"--allow-submit"];
        BOOL activate = [bools containsObject:@"--activate"];
        BOOL wantSnapshot = [bools containsObject:@"--snapshot"];
        BOOL compact = [bools containsObject:@"--compact"];
        if (!wantSnapshot && (vals[@"--max-text"] || vals[@"--max"] || vals[@"--max-refs"] ||
                              [bools containsObject:@"--interactive-only"] || [bools containsObject:@"--interactive"] ||
                              compact || [bools containsObject:@"--diff"])) {
            return [CmdResult fail:@"--max-text, --max-refs, --interactive-only, --compact and --diff require --snapshot on batch" code:1];
        }
        double batchTimeoutSec = 60.0;
        if (vals[@"--timeout"]) {
            double v = [vals[@"--timeout"] doubleValue];
            if (v > 0) batchTimeoutSec = v;
        }
        double batchDeadline = nowMono() + batchTimeoutSec;
        NSString *pErr = nil;
        NSString *payload = resolvePayload(spec, cwd, stdinData, &pErr);
        if (!payload) return [CmdResult fail:pErr code:1];
        id parsedSteps = jsonParse(payload);
        if (![parsedSteps isKindOfClass:[NSArray class]]) return [CmdResult fail:@"Batch payload must be a JSON array of step objects." code:1];
        NSMutableArray *stepsMut = [(NSArray *)parsedSteps mutableCopy];

        // H6 + H10: Validate every step & field type upfront before executing step 0
        NSString *valErr = nil; NSInteger badStep = -1;
        if (!validateBatchSteps(stepsMut, &valErr, &badStep)) {
            return [CmdResult rawErr:jsonEncode(@{@"ok": @NO, @"failedStep": @(badStep), @"error": valErr ?: @"Invalid batch step", @"steps": @[], @"receipt": @[]}, NO) code:1];
        }
        NSArray *steps = stepsMut;
        TabTarget btFix;
        BOOL btIsFixed = parseFixedTarget(target, &btFix);
        if (!btIsFixed && isInvalidFixedTarget(&btFix)) return [CmdResult fail:invalidFixedTargetError(target) code:1];

        BOOL (^isCoalescable)(NSDictionary *) = ^BOOL(NSDictionary *st) {
            NSString *op = st[@"op"] ?: @"";
            if ([op isEqualToString:@"read"] || [op isEqualToString:@"snapshot"] ||
                [op isEqualToString:@"press"] || [op isEqualToString:@"scroll"] || [op isEqualToString:@"upload"]) {
                return YES;
            }
            if (([op isEqualToString:@"click"] || [op isEqualToString:@"fill"]) && st[@"verify"] == nil) {
                return YES;
            }
            return NO;
        };

        BOOL batchMutating = NO;
        BOOL batchHasDataStep = NO;
        for (NSDictionary *st in steps) {
            NSString *op = st[@"op"] ?: @"";
            if ([op isEqualToString:@"read"] || [op isEqualToString:@"eval"] || [op isEqualToString:@"net"] ||
                [op isEqualToString:@"snapshot"] || [op isEqualToString:@"wait"]) {
                batchHasDataStep = YES;
            }
            if (!batchStepIsReadOnly(st)) {
                batchMutating = YES;
            }
        }

        BOOL needBatchSettle = wantSnapshot && batchMutating && !settleImmediate && waitExpr.length == 0;
        BOOL allCoalescable = (steps.count >= 1);
        for (NSDictionary *st in steps) {
            if (!isCoalescable(st)) { allCoalescable = NO; break; }
        }
        // Pin `active` to a concrete W:T tab + window ID + tab count up front whenever more than 1 AE runs (F4/G8/G6),
        // using a single stable per-document marker `window.__sctlDocId` (G33) shared across overlapping batches.
        CmdResult *(^makeBatchTimeoutResult)(NSUInteger, NSArray *) = ^CmdResult *(NSUInteger stepIdx, NSArray *stepsArr) {
            NSArray *arr = stepsArr ?: @[];
            return [CmdResult rawErr:jsonEncode(@{@"ok": @NO, @"failedStep": @(stepIdx), @"reason": @"BATCH_TIMEOUT", @"steps": arr, @"receipt": arr}, NO) code:2];
        };
        BOOL pinnedActiveBatch = NO;
        uint32_t pinnedBatchWid = 0;
        int pinnedTabCount = 0;
        if (btIsFixed && btFix.tab <= 0 && (!allCoalescable || wantSnapshot || waitExpr.length > 0)) {
            if (batchDeadline - nowMono() <= 0) return makeBatchTimeoutResult(0, @[]);
            __block int idx = 0, tcnt = 0;
            __block uint32_t wid = 0;
            dispatch_sync(gAEQueue, ^{
                double qRem = batchDeadline - nowMono();
                if (qRem <= 0) return;
                idx = aeGetCurrentTabIndexForWindowLockedWithTimeout(btFix.win, qRem);
                qRem = batchDeadline - nowMono();
                if (idx > 0 && qRem > 0) wid = aeGetWindowIdLockedWithTimeout(btFix.win, qRem);
                qRem = batchDeadline - nowMono();
                if (idx > 0 && wid > 0 && qRem > 0) tcnt = aeGetTabCountForWindowLockedWithTimeout(btFix.win, qRem);
            });
            if (nowMono() >= batchDeadline) return makeBatchTimeoutResult(0, @[]);
            if (idx <= 0 || wid == 0 || tcnt <= 0) return [CmdResult fail:@"Could not resolve the active tab" code:2];
            pinnedActiveBatch = YES;
            pinnedBatchWid = wid;
            pinnedTabCount = tcnt;
            target = [NSString stringWithFormat:@"%d:%d", btFix.win, idx];
        }
        // C8 + G4 + G6 + N1 + N2: Unified deadline-bounded window refresh, doc-ID planting, verified rebind, and wait helpers
        // shared by both coalesced and mixed batch paths.
        NSString *(^plantDocIdOnTab)(int, int, double, BOOL, BOOL *, NSString **, NSString **, int *) = ^NSString *(int pw, int pt, double lim, BOOL rejectBlank, BOOL *outBlank, NSString **outDocId, NSString **pErr, int *pCode) {
            if (outBlank) *outBlank = NO;
            if (lim <= 0) {
                if (pErr) *pErr = @"BATCH_TIMEOUT";
                if (pCode) *pCode = 2;
                return nil;
            }
            NSString *candId = uniqueSentinel(@"DOC");
            NSString *blankTok = rejectBlank ? uniqueSentinel(@"BLANK") : @"";
            NSString *setJs = rejectBlank
                ? [NSString stringWithFormat:@"(()=>{if(location.href==='about:blank')return %@;const d=(typeof window.__sctlDocId==='string'&&window.__sctlDocId)?window.__sctlDocId:(window.__sctlDocId=%@);return d;})()",
                    jsonStringLiteral(blankTok), jsonStringLiteral(candId)]
                : [NSString stringWithFormat:@"(()=>{const d=(typeof window.__sctlDocId==='string'&&window.__sctlDocId)?window.__sctlDocId:(window.__sctlDocId=%@);return d;})()",
                    jsonStringLiteral(candId)];
            NSString *res = aeRunJSOnTabSync(pw, pt, setJs, NO, MIN(5.0, lim), pErr, pCode);
            if (rejectBlank && [res isEqualToString:blankTok]) {
                if (outBlank) *outBlank = YES;
                return nil;
            }
            if (res.length == 0) return nil;
            if (outDocId) *outDocId = res;
            return [NSString stringWithFormat:@"window.__sctlDocId === %@", jsonStringLiteral(res)];
        };
        BOOL (^refreshPinnedWin)(int, BOOL, double, int *) = ^BOOL(int tabIdx, BOOL needTabCountCheck, double dl, int *ioWin) {
            if (pinnedBatchWid == 0) return YES;
            double effDl = MIN(dl, batchDeadline);
            if (effDl - nowMono() <= 0) return NO;
            __block int curW = 0, curCnt = -1;
            dispatch_sync(gAEQueue, ^{
                double qRem = effDl - nowMono();
                if (qRem <= 0) return;
                curW = aeFindWindowIndexByIdLockedWithTimeout(pinnedBatchWid, qRem);
                qRem = effDl - nowMono();
                if (curW > 0 && needTabCountCheck && qRem > 0) curCnt = aeGetTabCountForWindowLockedWithTimeout(curW, qRem);
            });
            if (curW <= 0) return NO;
            if (needTabCountCheck && (curCnt <= 0 || tabIdx > curCnt || (pinnedTabCount > 0 && curCnt < pinnedTabCount))) return NO;
            if (ioWin) *ioWin = curW;
            return YES;
        };
        BOOL (^tryRebindPinnedTab)(int, BOOL, double, BOOL, NSString *__autoreleasing *, NSString *__autoreleasing *, int *, BOOL *) = ^BOOL(int tabIdx, BOOL allowRebind, double dl, BOOL rejectBlank, NSString *__autoreleasing *ioDocId, NSString *__autoreleasing *ioVerify, int *ioWin, BOOL *outProvisionalBlank) {
            if (outProvisionalBlank) *outProvisionalBlank = NO;
            if (!pinnedActiveBatch || !allowRebind || pinnedBatchWid == 0) return NO;
            double effDl = MIN(dl, batchDeadline);
            if (effDl - nowMono() <= 0) return NO;
            __block int curW = 0, curCnt = -1;
            dispatch_sync(gAEQueue, ^{
                double qRem = effDl - nowMono();
                if (qRem <= 0) return;
                curW = aeFindWindowIndexByIdLockedWithTimeout(pinnedBatchWid, qRem);
                qRem = effDl - nowMono();
                if (curW > 0 && qRem > 0) curCnt = aeGetTabCountForWindowLockedWithTimeout(curW, qRem);
            });
            if (curW <= 0 || curCnt <= 0) return NO;
            if (tabIdx > curCnt || (pinnedTabCount > 0 && curCnt < pinnedTabCount)) return NO;
            NSString *prevDocId = ioDocId ? *ioDocId : nil;
            if (curCnt > 1 && prevDocId.length > 0 && aeDocIdExistsInOtherTab(curW, tabIdx, curCnt, prevDocId, MIN(3.0, effDl - nowMono()))) return NO;
            double remBind = effDl - nowMono();
            if (remBind <= 0) return NO;
            NSString *newDocId = nil, *reErr = nil; int reCode = 0;
            NSString *renewed = plantDocIdOnTab(curW, tabIdx, remBind, rejectBlank, outProvisionalBlank, &newDocId, &reErr, &reCode);
            if (!renewed) return NO;
            if (ioWin) *ioWin = curW;
            if (ioDocId) *ioDocId = newDocId;
            if (ioVerify) *ioVerify = renewed;
            return YES;
        };
        BOOL (^rebindPinnedTabLoop)(int, BOOL, double, BOOL, NSString *__autoreleasing *, NSString *__autoreleasing *, int *) = ^BOOL(int tabIdx, BOOL allowRebind, double dl, BOOL rejectBlank, NSString *__autoreleasing *ioDocId, NSString *__autoreleasing *ioVerify, int *ioWin) {
            double effDl = MIN(dl, batchDeadline);
            while (nowMono() < effDl) {
                BOOL provisionalBlank = NO;
                if (tryRebindPinnedTab(tabIdx, allowRebind, effDl, rejectBlank, ioDocId, ioVerify, ioWin, &provisionalBlank)) return YES;
                if (provisionalBlank && nowMono() < effDl) {
                    double sl = MIN(0.020, effDl - nowMono());
                    if (sl > 0) usleep((useconds_t)(sl * 1e6));
                } else {
                    break;
                }
            }
            return NO;
        };
        NSDictionary *(^waitPinnedWithRebind)(int *, int, NSString *__autoreleasing *, NSString *__autoreleasing *, BOOL, NSString *, NSString *, NSString *, NSString *, double, double, NSString **, NSString **) = ^NSDictionary *(int *ioWin, int tabIdx, NSString *__autoreleasing *ioVerify, NSString *__autoreleasing *ioDocId, BOOL allowRebind, NSString *expUrl, NSString *ndl, NSString *mType, NSString *expr, double dl, double ivSec, NSString **uVer, NSString **uUrl) {
            double waitStart = nowMono();
            double effDl = MIN(dl, batchDeadline);
            NSDictionary *vr = waitExprOnTabDeadlineEx(*ioWin, tabIdx, ioVerify ? *ioVerify : nil, expUrl, ndl, mType, expr, effDl, ivSec, uVer, uUrl);
            while (![vr[@"ok"] boolValue] && [vr[@"tabChanged"] boolValue] && allowRebind && pinnedActiveBatch && pinnedBatchWid != 0 && nowMono() < effDl) {
                BOOL provisionalBlank = NO;
                if (tryRebindPinnedTab(tabIdx, YES, effDl, YES, ioDocId, ioVerify, ioWin, &provisionalBlank)) {
                    vr = waitExprOnTabDeadlineEx(*ioWin, tabIdx, ioVerify ? *ioVerify : nil, nil, nil, nil, expr, effDl, ivSec, uVer, uUrl);
                } else if (provisionalBlank && nowMono() < effDl) {
                    double sl = MIN(0.020, effDl - nowMono());
                    if (sl > 0) usleep((useconds_t)(sl * 1e6));
                } else {
                    break;
                }
            }
            // N1: Only convert tabChanged to timeout when effDl actually expired (never mask a real early tab swap).
            if (![vr[@"ok"] boolValue] && [vr[@"tabChanged"] boolValue] && nowMono() >= effDl) {
                return @{@"ok": @NO, @"timeout": @YES, @"elapsedMs": @((long)((nowMono() - waitStart) * 1000.0)), @"expr": expr ?: @""};
            }
            return vr;
        };
        // N-R8-1 + G1 + G2 + G4 + C2 + G3 + C7: Poll an unverified nav-commit wait while rejecting provisional about:blank
        // (unless navigating to about:blank), keeping full MIN(10.0, rem) timeout per AE, and refreshing pinnedBatchWid
        // right before an AE when >= 250ms elapsed, on AE error, and immediately after a truthy match.
        NSDictionary *(^waitNavCommitVerifiedWin)(int *, int, NSString *, BOOL, double, double) = ^NSDictionary *(int *ioWin, int tabIdx, NSString *expr, BOOL rejectBlank, double dl, double ivSec) {
            double waitStart = nowMono();
            double effDl = MIN(dl, batchDeadline);
            NSString *effExpr = rejectBlank
                ? [NSString stringWithFormat:@"(location.href !== 'about:blank' && Boolean(%@))", expr ?: @"true"]
                : (expr ?: @"true");
            if (pinnedBatchWid == 0) {
                return waitExprOnTabDeadlineEx(*ioWin, tabIdx, nil, nil, nil, nil, effExpr, effDl, ivSec, nil, nil);
            }
            NSString *wrapped = [NSString stringWithFormat:@"try{Boolean(%@)?'1':''}catch(e){''}", effExpr];
            double lastRefresh = waitStart;
            int attempt = 0;
            while (1) {
                double remW = effDl - nowMono();
                if (remW <= 0) {
                    return @{@"ok": @NO, @"timeout": @YES, @"elapsedMs": @((long)((nowMono() - waitStart) * 1000.0)), @"expr": expr ?: @""};
                }
                if ((nowMono() - lastRefresh) >= 0.25) {
                    if (!refreshPinnedWin(tabIdx, NO, effDl, ioWin)) {
                        long msNow = (long)((nowMono() - waitStart) * 1000.0);
                        if (nowMono() >= effDl) return @{@"ok": @NO, @"timeout": @YES, @"elapsedMs": @(msNow), @"expr": expr ?: @""};
                        return @{@"ok": @NO, @"tabChanged": @YES, @"elapsedMs": @(msNow), @"expr": expr ?: @""};
                    }
                    lastRefresh = nowMono();
                    remW = effDl - nowMono();
                    if (remW <= 0) {
                        return @{@"ok": @NO, @"timeout": @YES, @"elapsedMs": @((long)((nowMono() - waitStart) * 1000.0)), @"expr": expr ?: @""};
                    }
                }
                int waitWin = *ioWin;
                NSString *wErr = nil; int wCode = 0;
                NSString *res = aeRunJSOnTabSync(waitWin, tabIdx, wrapped, NO, MIN(10.0, remW), &wErr, &wCode);
                long totalMs = (long)((nowMono() - waitStart) * 1000.0);
                if ([res isEqualToString:@"1"]) {
                    if (!refreshPinnedWin(tabIdx, NO, effDl, ioWin)) {
                        if (nowMono() >= effDl) return @{@"ok": @NO, @"timeout": @YES, @"elapsedMs": @(totalMs), @"expr": expr ?: @""};
                        return @{@"ok": @NO, @"tabChanged": @YES, @"elapsedMs": @(totalMs), @"expr": expr ?: @""};
                    }
                    lastRefresh = nowMono();
                    if (*ioWin == waitWin) {
                        return @{@"ok": @YES, @"elapsedMs": @(totalMs), @"expr": expr ?: @""};
                    }
                    continue;
                }
                if (nowMono() >= effDl) {
                    return @{@"ok": @NO, @"timeout": @YES, @"elapsedMs": @(totalMs), @"expr": expr ?: @""};
                }
                if (!res) {
                    if (!refreshPinnedWin(tabIdx, NO, effDl, ioWin)) {
                        if (nowMono() >= effDl) return @{@"ok": @NO, @"timeout": @YES, @"elapsedMs": @(totalMs), @"expr": expr ?: @""};
                        return @{@"ok": @NO, @"tabChanged": @YES, @"elapsedMs": @(totalMs), @"expr": expr ?: @""};
                    }
                    lastRefresh = nowMono();
                }
                double stepSleep = (ivSec > 0) ? ivSec : (attempt < 5 ? 0.008 : (attempt < 15 ? 0.025 : 0.100));
                attempt++;
                double left = effDl - nowMono();
                if (left <= 0) {
                    return @{@"ok": @NO, @"timeout": @YES, @"elapsedMs": @((long)((nowMono() - waitStart) * 1000.0)), @"expr": expr ?: @""};
                }
                usleep((useconds_t)(MIN(stepSleep, left) * 1e6));
            }
        };
        if (allCoalescable) {
            NSMutableArray *chunk = [NSMutableArray arrayWithCapacity:steps.count];
            for (NSUInteger j = 0; j < steps.count; j++) {
                NSMutableDictionary *st = [steps[j] mutableCopy];
                st[@"_stepIdx"] = @(j);
                NSString *op = st[@"op"] ?: @"";
                if ([op isEqualToString:@"fill"] && [st[@"files"] isKindOfClass:[NSDictionary class]]) {
                    NSMutableDictionary *fd = [NSMutableDictionary dictionary];
                    for (NSString *k in (NSDictionary *)st[@"files"]) {
                        NSString *fErr = nil;
                        NSDictionary *fi = readFileBase64([NSString stringWithFormat:@"%@", st[@"files"][k]], cwd, &fErr);
                        if (!fi) return [CmdResult fail:fErr code:1];
                        fd[k] = fi;
                    }
                    st[@"_filesData"] = fd;
                } else if ([op isEqualToString:@"upload"]) {
                    NSString *fErr = nil;
                    NSDictionary *fi = readFileBase64([NSString stringWithFormat:@"%@", st[@"path"] ?: @""], cwd, &fErr);
                    if (!fi) return [CmdResult fail:fErr code:1];
                    st[@"_fileData"] = fi;
                }
                [chunk addObject:st];
            }
            NSString *baseCall = [NSString stringWithFormat:@"window.__sctl.runDomBatch(%@, %@)",
                jsonEncode(chunk, NO), allowSubmit ? @"true" : @"false"];
            BOOL coalCaptureDocId = (pinnedActiveBatch && (wantSnapshot || waitExpr.length > 0));
            // G4 + G25 + G33 + C28/G34: Reuse or assign a single stable window.__sctlDocId inline in the coalesced call
            // using safeStringify so Prototype.js Array.prototype.toJSON cannot corrupt the receipt (0 extra AEs).
            NSString *call = baseCall;
            if (coalCaptureDocId) {
                NSString *candId = uniqueSentinel(@"DOC");
                call = [NSString stringWithFormat:
                    @"(()=>{const _d=(typeof window.__sctlDocId==='string'&&window.__sctlDocId)?window.__sctlDocId:(window.__sctlDocId=%@);%@const _ss=window.__sctl.safeStringify||JSON.stringify;const _r=JSON.parse(%@);_r._docId=_d;return _ss(_r);})()",
                    jsonStringLiteral(candId), needBatchSettle ? settleArmJS() : @"", baseCall];
            } else if (needBatchSettle) {
                call = [NSString stringWithFormat:@"(()=>{%@return %@;})()", settleArmJS(), baseCall];
            }
            int bw = 1;
            int bt = 0, bcode = 0; NSString *berr = nil;
            NSString *coalResolvedUrl = nil, *coalResolvedMatchType = nil;
            double rem = batchDeadline - nowMono();
            if (rem <= 0) return makeBatchTimeoutResult(0, @[]);
            NSString *raw = evalRuntimeTargetEx(target, call, activate, batchMutating, rem, &bw, &bt, &coalResolvedUrl, &coalResolvedMatchType, &berr, &bcode);
            if (!raw) {
                // G7: Always return structured BATCH_TIMEOUT whenever batchDeadline is exhausted on coalesced batches.
                if (nowMono() >= batchDeadline || [berr isEqualToString:@"BATCH_TIMEOUT"] ||
                    ([berr containsString:@"-1712"] && nowMono() >= batchDeadline - 0.025)) {
                    return makeBatchTimeoutResult(0, @[]);
                }
                return [CmdResult fail:berr code:bcode];
            }
            NSDictionary *cr = jsonParse(raw);
            if (![cr isKindOfClass:[NSDictionary class]]) return [CmdResult fail:@"Invalid JSON from coalesced batch" code:3];
            NSArray *subReceipt = [cr[@"receipt"] isKindOfClass:[NSArray class]] ? cr[@"receipt"] : @[];
            if (![cr[@"ok"] boolValue]) {
                int rc = cr[@"exitCode"] ? [cr[@"exitCode"] intValue] : 3;
                NSMutableDictionary *failObj = [@{@"ok": @NO, @"failedStep": cr[@"failedStep"] ?: @0, @"steps": subReceipt, @"receipt": subReceipt} mutableCopy];
                if (cr[@"error"]) failObj[@"error"] = cr[@"error"];
                if (cr[@"blocked"]) failObj[@"blocked"] = cr[@"blocked"];
                if (cr[@"reason"]) failObj[@"reason"] = cr[@"reason"];
                if (cr[@"hint"]) failObj[@"hint"] = cr[@"hint"];
                if (cr[@"clicksDelivered"]) failObj[@"clicksDelivered"] = cr[@"clicksDelivered"];
                if (cr[@"pressesDelivered"]) failObj[@"pressesDelivered"] = cr[@"pressesDelivered"];
                if ([cr[@"indeterminate"] boolValue] || [cr[@"clicksDelivered"] integerValue] > 0 || [cr[@"pressesDelivered"] integerValue] > 0) failObj[@"indeterminate"] = @YES;
                return [CmdResult rawErr:jsonEncode(failObj, NO) code:rc];
            }
            NSString *obsUrl = nil;
            if (subReceipt.count > 0 && [subReceipt.lastObject isKindOfClass:[NSDictionary class]]) {
                id uObj = subReceipt.lastObject[@"url"];
                if ([uObj isKindOfClass:[NSString class]]) obsUrl = uObj;
            }
            BOOL tabLookupTimedOut = NO;
            int reportTab = (bt > 0) ? bt : resolveActiveTabIndexCachedDeadline(obsUrl, bw, batchDeadline, &tabLookupTimedOut);
            if (tabLookupTimedOut) return makeBatchTimeoutResult(steps.count, subReceipt);
            // G25 + C1 + C2 + C3 + C4 + C6 + G5 + C21 + C25: Preserve document identity through trailing wait/snapshot;
            // for read-only needle batches prefer fresh non-blank obsUrl else resolved URL from evalRuntimeTargetEx.
            NSString *coalDocId = [cr[@"_docId"] isKindOfClass:[NSString class]] ? cr[@"_docId"] : nil;
            NSString *coalVerify = nil;
            NSString *coalNeedle = (!btIsFixed && target.length > 0 && !batchMutating) ? target.lowercaseString : nil;
            NSString *coalMatchType = nil;
            NSString *coalExpectedUrl = pickCoalescedExpectedUrl(obsUrl, coalResolvedUrl);
            if (pinnedActiveBatch && coalDocId.length > 0) {
                coalVerify = [NSString stringWithFormat:@"window.__sctlDocId === %@", jsonStringLiteral(coalDocId)];
            } else if (coalNeedle.length > 0) {
                coalMatchType = coalResolvedMatchType ?: @"url";
                coalVerify = buildTabVerifyExpr(coalNeedle, coalMatchType, nil, NO);
            }
            NSMutableDictionary *resp = [@{@"ok": @YES, @"window": @(bw), @"tab": @(reportTab), @"coalesced": @(steps.count), @"steps": subReceipt} mutableCopy];
            if (waitExpr.length > 0) {
                if (!refreshPinnedWin(reportTab, coalVerify.length == 0, batchDeadline, &bw)) {
                    if (nowMono() >= batchDeadline) return makeBatchTimeoutResult(steps.count, subReceipt);
                    return [CmdResult fail:@"Tab identity changed during batch." code:2];
                }
                resp[@"window"] = @(bw);
                NSDictionary *vr = waitPinnedWithRebind(&bw, reportTab, &coalVerify, &coalDocId, YES,
                    coalNeedle.length > 0 ? coalExpectedUrl : nil, coalNeedle, coalMatchType, waitExpr, batchDeadline, 0, NULL, NULL);
                resp[@"window"] = @(bw);
                resp[@"verified"] = vr[@"ok"];
                resp[@"settled"] = vr[@"ok"];
                resp[@"waitedMs"] = vr[@"elapsedMs"] ?: @0;
                resp[@"settleMs"] = vr[@"elapsedMs"] ?: @0;
                if (![vr[@"ok"] boolValue]) {
                    resp[@"ok"] = @NO;
                    if ([vr[@"tabChanged"] boolValue] && nowMono() < batchDeadline) {
                        resp[@"reason"] = @"TAB_CHANGED";
                    } else {
                        resp[@"timeout"] = @YES;
                        // G7: Include structured BATCH_TIMEOUT fields when batchDeadline expired during --wait-until.
                        if (nowMono() >= batchDeadline) {
                            resp[@"reason"] = @"BATCH_TIMEOUT";
                            resp[@"failedStep"] = @(steps.count);
                            resp[@"receipt"] = subReceipt;
                        }
                    }
                    return [CmdResult rawErr:jsonEncode(resp, NO) code:2];
                }
            }
            if (wantSnapshot) {
                if (!refreshPinnedWin(reportTab, coalVerify.length == 0, batchDeadline, &bw)) {
                    if (nowMono() >= batchDeadline) return makeBatchTimeoutResult(steps.count, subReceipt);
                    return [CmdResult fail:@"Tab identity changed during batch." code:2];
                }
                resp[@"window"] = @(bw);
                if (batchDeadline - nowMono() <= 0) return makeBatchTimeoutResult(steps.count, subReceipt);
                if (needBatchSettle) {
                    double settleDl = MIN(batchDeadline, nowMono() + SETTLE_MAX_SEC);
                    NSDictionary *sr = waitPinnedWithRebind(&bw, reportTab, &coalVerify, &coalDocId, YES, nil, nil, nil, settleExprJS(), settleDl, 0.008, NULL, NULL);
                    resp[@"window"] = @(bw);
                    resp[@"settled"] = sr[@"ok"];
                    resp[@"settleMs"] = sr[@"elapsedMs"] ?: @0;
                } else if (waitExpr.length == 0) {
                    resp[@"settled"] = @YES;
                    resp[@"settleMs"] = @0;
                }
                if (batchDeadline - nowMono() <= 0) return makeBatchTimeoutResult(steps.count, subReceipt);
                if (!refreshPinnedWin(reportTab, coalVerify.length == 0, batchDeadline, &bw)) {
                    if (nowMono() >= batchDeadline) return makeBatchTimeoutResult(steps.count, subReceipt);
                    return [CmdResult fail:@"Tab identity changed during batch." code:2];
                }
                resp[@"window"] = @(bw);
                double snapRem = batchDeadline - nowMono();
                if (snapRem <= 0) return makeBatchTimeoutResult(steps.count, subReceipt);
                NSString *sErr = nil; int sCode = 0; BOOL snapShifted = NO;
                NSString *sRaw = evalRuntimeOnVerifiedTabEx(bw, reportTab, coalVerify, snapshotCallJS(vals, bools), NO, MIN(10.0, snapRem), &sErr, &sCode, &snapShifted);
                while (!sRaw && snapShifted && nowMono() < batchDeadline) {
                    if (rebindPinnedTabLoop(reportTab, YES, batchDeadline, YES, &coalDocId, &coalVerify, &bw)) {
                        resp[@"window"] = @(bw);
                        double snapRem2 = batchDeadline - nowMono();
                        if (snapRem2 <= 0) break;
                        snapShifted = NO;
                        sRaw = evalRuntimeOnVerifiedTabEx(bw, reportTab, coalVerify, snapshotCallJS(vals, bools), NO, MIN(10.0, snapRem2), &sErr, &sCode, &snapShifted);
                    } else {
                        break;
                    }
                }
                if (!sRaw && nowMono() >= batchDeadline) return makeBatchTimeoutResult(steps.count, subReceipt);
                if (!sRaw && snapShifted) {
                    return [CmdResult fail:@"Tab identity changed before batch snapshot." code:2];
                }
                NSDictionary *snap = sRaw ? jsonParse(sRaw) : nil;
                if ([snap isKindOfClass:[NSDictionary class]]) {
                    if (compact && !batchHasDataStep && [snap[@"compact"] isKindOfClass:[NSString class]]) {
                        NSString *ct = (NSString *)snap[@"compact"];
                        NSMutableArray<NSString *> *tags = [NSMutableArray array];
                        if (![resp[@"settled"] boolValue]) [tags addObject:@"[unsettled]"];
                        if (receiptHasUnverified(subReceipt)) [tags addObject:@"[unverified-async-check]"];
                        if (tags.count > 0) ct = [NSString stringWithFormat:@"%@\n%@", [tags componentsJoinedByString:@" "], ct];
                        return [CmdResult ok:ct];
                    }
                    resp[@"snapshot"] = snap;
                } else {
                    if (nowMono() >= batchDeadline) return makeBatchTimeoutResult(steps.count, subReceipt);
                    resp[@"snapshot"] = [NSNull null];
                    resp[@"snapshotError"] = sErr ?: @"Invalid JSON from snapshot";
                }
            }
            return [CmdResult ok:jsonEncode(resp, YES)];
        }

        __block int w = 1;
        int t = 0, code = 0; NSString *err = nil;
        __block NSString *verifyExpr = nil, *expectedUrl = nil;
        NSString *batchMatchType = nil;
        if (!resolveTargetVerifiedDeadlineEx(target, batchDeadline, &w, &t, &verifyExpr, &expectedUrl, &batchMatchType, &err, &code)) {
            if (nowMono() >= batchDeadline) return makeBatchTimeoutResult(0, @[]);
            return [CmdResult fail:err code:code];
        }
        TabTarget batchTt;
        BOOL batchIsNeedle = !parseFixedTarget(target, &batchTt);
        NSString *needleLower = batchIsNeedle ? target.lowercaseString : nil;
        // G14 + C12: For all-read-only mixed needle batches, match the needle (preserving matchType) so SPA replaceState
        // does not trigger false TAB_CHANGED, while keeping expectedUrl so provisional about:blank waits still detect NAV_PENDING.
        if (batchIsNeedle && !batchMutating && !pinnedActiveBatch && needleLower.length > 0) {
            verifyExpr = buildTabVerifyExpr(needleLower, batchMatchType ?: @"url", nil, NO);
        }
        if (activate) {
            NSString *lockErr = nil;
            int actLockFd = acquireOsInputLock(&lockErr);
            if (actLockFd < 0) return [CmdResult fail:lockErr ?: @"Failed to acquire OS input lock for batch --activate" code:2];
            __block BOOL fOk = NO; __block NSString *fErr = nil;
            dispatch_sync(gAEQueue, ^{ fOk = aeFocusTabLocked(w, t, &fErr); });
            releaseOsInputLock(actLockFd);
            if (!fOk) return [CmdResult fail:fErr ?: @"Failed to activate Safari tab" code:3];
        }
        // G8 + C17 + C18 + C22 + G24 + G33 + G11: For multi-step `batch active`, bind to a single stable per-document marker
        // `window.__sctlDocId`. Keep read-only rebind identity (`readDocId`/`readVerifyExpr`) separate from mutation-approved
        // identity (`batchDocId`/`verifyExpr`) while `allowNavRebind == NO` so read-only steps cannot move a subsequent click.
        __block NSString *batchDocId = nil;
        if (pinnedActiveBatch) {
            NSString *initDoc = nil;
            NSString *tokVerify = plantDocIdOnTab(w, t, batchDeadline - nowMono(), NO, NULL, &initDoc, &err, &code);
            if (!tokVerify) {
                if (nowMono() >= batchDeadline || [err isEqualToString:@"BATCH_TIMEOUT"]) return makeBatchTimeoutResult(0, @[]);
                return [CmdResult fail:err ?: @"Failed to bind batch active tab identity" code:code ?: 2];
            }
            batchDocId = initDoc;
            verifyExpr = tokVerify;
            expectedUrl = nil;
        }
        __block NSString *readDocId = batchDocId;
        __block NSString *readVerifyExpr = verifyExpr;
        __block BOOL allowNavRebind = NO;
        NSMutableArray *receipt = [NSMutableArray array];
        // N-R5-3 + G7: Consistently return structured BATCH_TIMEOUT JSON whenever batchDeadline is exhausted on any step.
        CmdResult *(^batchFailResult)(NSUInteger, NSString *, int) = ^CmdResult *(NSUInteger stepIdx, NSString *e, int c) {
            if (nowMono() >= batchDeadline || [e isEqualToString:@"BATCH_TIMEOUT"]) {
                return makeBatchTimeoutResult(stepIdx, receipt);
            }
            return [CmdResult fail:e code:c];
        };
        NSString *(^evalBatchVerified)(NSString *, double, BOOL, NSString **, int *) = ^NSString *(NSString *callExpr, double lim, BOOL isReadOnlyStep, NSString **eOut, int *cOut) {
            BOOL useReadLane = (pinnedActiveBatch && isReadOnlyStep && !allowNavRebind);
            BOOL canRebind = isReadOnlyStep ? YES : allowNavRebind;
            NSString *curVer = useReadLane ? readVerifyExpr : verifyExpr;
            BOOL shifted = NO;
            NSString *r = evalRuntimeOnVerifiedTabEx(w, t, curVer, callExpr, NO, lim, eOut, cOut, &shifted);
            while (!r && shifted && nowMono() < batchDeadline) {
                NSString *tmpDoc = useReadLane ? readDocId : batchDocId;
                NSString *tmpVer = curVer;
                int tmpW = w;
                if (rebindPinnedTabLoop(t, canRebind, batchDeadline, YES, &tmpDoc, &tmpVer, &tmpW)) {
                    w = tmpW;
                    curVer = tmpVer;
                    if (useReadLane) {
                        readDocId = tmpDoc;
                        readVerifyExpr = tmpVer;
                    } else {
                        batchDocId = tmpDoc;
                        verifyExpr = tmpVer;
                        expectedUrl = nil;
                    }
                    double rem2 = MIN(lim, batchDeadline - nowMono());
                    if (rem2 <= 0) {
                        if (eOut) *eOut = @"BATCH_TIMEOUT";
                        if (cOut) *cOut = 2;
                        return nil;
                    }
                    shifted = NO;
                    r = evalRuntimeOnVerifiedTabEx(w, t, curVer, callExpr, NO, rem2, eOut, cOut, &shifted);
                } else {
                    break;
                }
            }
            return r;
        };
        BOOL mixedArmedSettle = NO;
        BOOL unconfirmedHistoryLast = NO;
        NSString *ensureArmJS = settleEnsureArmJS();
        NSString *pendingNavPrevUrl = nil;
        NSString *pendingNavTok = nil;
        BOOL pendingNavRejectBlank = NO;
        for (NSUInteger i = 0; i < steps.count; i++) {
            double rem = batchDeadline - nowMono();
            if (rem <= 0) return makeBatchTimeoutResult(i, receipt);
            if (pinnedBatchWid > 0) {
                NSString *curOp = [steps[i][@"op"] isKindOfClass:[NSString class]] ? steps[i][@"op"] : @"";
                if (![curOp isEqualToString:@"sleep"]) {
                    if (!refreshPinnedWin(t, NO, batchDeadline, &w)) {
                        invalidateTabCache();
                        return batchFailResult(i, @"Tab identity changed (window closed) during batch.", 2);
                    }
                    rem = batchDeadline - nowMono();
                    if (rem <= 0) return makeBatchTimeoutResult(i, receipt);
                }
            }
            if (isCoalescable(steps[i]) && i + 1 < steps.count && isCoalescable(steps[i + 1])) {
                NSMutableArray *chunk = [NSMutableArray array];
                BOOL chunkMutating = NO;
                BOOL chunkMayNavigate = NO;
                NSUInteger j = i;
                while (j < steps.count && isCoalescable(steps[j])) {
                    NSMutableDictionary *st = [steps[j] mutableCopy];
                    st[@"_stepIdx"] = @(j);
                    NSString *op = st[@"op"] ?: @"";
                    if (!batchStepIsReadOnly(st)) {
                        chunkMutating = YES;
                        // C1/G1: scroll does not navigate by itself, so a [scroll, read] chunk must not enable allowNavRebind.
                        if (![op isEqualToString:@"scroll"]) chunkMayNavigate = YES;
                    }
                    if ([op isEqualToString:@"fill"] && [st[@"files"] isKindOfClass:[NSDictionary class]]) {
                        NSMutableDictionary *fd = [NSMutableDictionary dictionary];
                        for (NSString *k in (NSDictionary *)st[@"files"]) {
                            NSString *fErr = nil;
                            NSDictionary *fi = readFileBase64([NSString stringWithFormat:@"%@", st[@"files"][k]], cwd, &fErr);
                            if (!fi) return [CmdResult fail:fErr code:1];
                            fd[k] = fi;
                        }
                        st[@"_filesData"] = fd;
                    } else if ([op isEqualToString:@"upload"]) {
                        NSString *fErr = nil;
                        NSDictionary *fi = readFileBase64([NSString stringWithFormat:@"%@", st[@"path"] ?: @""], cwd, &fErr);
                        if (!fi) return [CmdResult fail:fErr code:1];
                        st[@"_fileData"] = fi;
                    }
                    [chunk addObject:st];
                    j++;
                }
                NSString *baseCall = [NSString stringWithFormat:@"window.__sctl.runDomBatch(%@, %@)",
                    jsonEncode(chunk, NO), allowSubmit ? @"true" : @"false"];
                // G4 + G8: Skip arming for read-only chunks, immediate, or wait-until; reuse active tracking across chunks.
                NSString *call = (needBatchSettle && chunkMutating)
                    ? [NSString stringWithFormat:@"(()=>{%@return %@;})()", mixedArmedSettle ? ensureArmJS : settleArmJS(), baseCall]
                    : baseCall;
                if (needBatchSettle && chunkMutating) mixedArmedSettle = YES;
                NSString *raw = evalBatchVerified(call, MIN(25.0, rem), !chunkMutating, &err, &code);
                if (!raw) return batchFailResult(i, err, code);
                NSDictionary *cr = jsonParse(raw);
                if (![cr isKindOfClass:[NSDictionary class]]) return [CmdResult fail:@"Invalid JSON from coalesced batch" code:3];
                NSArray *subReceipt = cr[@"receipt"];
                if ([subReceipt isKindOfClass:[NSArray class]]) [receipt addObjectsFromArray:subReceipt];
                if (![cr[@"ok"] boolValue]) {
                    int rc = cr[@"exitCode"] ? [cr[@"exitCode"] intValue] : 3;
                    NSMutableDictionary *failObj = [@{@"ok": @NO, @"failedStep": cr[@"failedStep"] ?: @(i), @"steps": receipt, @"receipt": receipt} mutableCopy];
                    if (cr[@"error"]) failObj[@"error"] = cr[@"error"];
                    if (cr[@"blocked"]) failObj[@"blocked"] = cr[@"blocked"];
                    if (cr[@"reason"]) failObj[@"reason"] = cr[@"reason"];
                    if (cr[@"hint"]) failObj[@"hint"] = cr[@"hint"];
                    return [CmdResult rawErr:jsonEncode(failObj, NO) code:rc];
                }
                if (j < steps.count && subReceipt.count > 0) {
                    id lastStep = subReceipt.lastObject;
                    NSString *nextOp = [steps[j][@"op"] isKindOfClass:[NSString class]] ? steps[j][@"op"] : @"";
                    if ([lastStep isKindOfClass:[NSDictionary class]] && [lastStep[@"op"] isEqualToString:@"fill"] &&
                        fillResultHasUnverified((NSDictionary *)lastStep) &&
                        ![nextOp isEqualToString:@"wait"]) {
                        return [CmdResult rawErr:jsonEncode(@{@"ok": @NO, @"error": @"UNVERIFIED_ASYNC_CHECK", @"failedStep": @(j - 1), @"steps": receipt, @"receipt": receipt}, NO) code:3];
                    }
                }
                if (chunkMutating) {
                    pendingNavPrevUrl = nil;
                    pendingNavTok = nil;
                    if (chunkMayNavigate) allowNavRebind = YES;
                }
                i = j - 1;
                continue;
            }
            NSDictionary *s = steps[i];
            NSString *op = s[@"op"] ?: @"";
            if ([op isEqualToString:@"sleep"]) {
                double sec = s[@"seconds"] ? [s[@"seconds"] doubleValue] : 0.5;
                if (sec > rem) return makeBatchTimeoutResult(i, receipt);
                if (sec > 0) usleep((useconds_t)(sec * 1e6));
                [receipt addObject:@{@"step": @(i), @"op": op, @"ok": @YES}];
            } else if ([op isEqualToString:@"navigate"]) {
                NSString *url = [NSString stringWithFormat:@"%@", s[@"url"] ?: @""];
                if (needBatchSettle) {
                    NSString *aErr = nil; int aCode = 0;
                    // G3: Reuse active tracking on same-document hash navigate so pending timers/fetches from earlier steps survive.
                    (void)aeRunJSOnTabSync(w, t, mixedArmedSettle ? ensureArmJS : settleArmJS(), NO, MIN(5.0, rem), &aErr, &aCode);
                    mixedArmedSettle = YES;
                }
                NSString *stepNavTok = nil;
                BOOL stepNavTokSet = NO, stepSameDocHash = NO;
                BOOL hasNextStep = (i + 1 < steps.count);
                if (wantSnapshot || waitExpr.length > 0 || s[@"verify"] != nil || hasNextStep || pinnedActiveBatch) {
                    stepNavTok = uniqueSentinel(@"BNAV");
                    NSString *tErr = nil; int tCode = 0;
                    NSString *navMiss = uniqueSentinel(@"TAB_MISS");
                    double navRem = batchDeadline - nowMono();
                    if (navRem <= 0) return makeBatchTimeoutResult(i, receipt);
                    NSString *tokJs = wrapVerifiedRawJS(verifyExpr, navMiss, buildNavTokenClassifyJS(stepNavTok, url));
                    NSString *tRes = aeRunJSOnTabSync(w, t, tokJs, NO, MIN(3.0, navRem), &tErr, &tCode);
                    while (verifyExpr.length > 0 && [tRes isEqualToString:navMiss] && nowMono() < batchDeadline) {
                        if (!rebindPinnedTabLoop(t, allowNavRebind, batchDeadline, YES, &batchDocId, &verifyExpr, &w)) break;
                        expectedUrl = nil;
                        double navRem2 = batchDeadline - nowMono();
                        if (navRem2 <= 0) return makeBatchTimeoutResult(i, receipt);
                        tokJs = wrapVerifiedRawJS(verifyExpr, navMiss, buildNavTokenClassifyJS(stepNavTok, url));
                        tRes = aeRunJSOnTabSync(w, t, tokJs, NO, MIN(3.0, navRem2), &tErr, &tCode);
                    }
                    // G12: Fail closed if pre-navigate identity verification fails or returns unexpected output.
                    if (!tRes && (verifyExpr.length > 0 || pinnedActiveBatch || nowMono() >= batchDeadline)) {
                        return batchFailResult(i, tErr ?: @"Failed to verify tab identity before batch navigate.", tCode ?: 2);
                    }
                    if (verifyExpr.length > 0 && [tRes isEqualToString:navMiss]) {
                        invalidateTabCache();
                        return batchFailResult(i, @"Tab identity changed before batch navigate.", 2);
                    }
                    if (pinnedActiveBatch && ![tRes isEqualToString:@"same"] && ![tRes isEqualToString:@"new"]) {
                        invalidateTabCache();
                        return batchFailResult(i, @"Tab identity verification returned unexpected result before batch navigate.", 2);
                    }
                    if ([tRes isEqualToString:@"same"]) { stepNavTokSet = YES; stepSameDocHash = YES; }
                    else if ([tRes isEqualToString:@"new"]) { stepNavTokSet = YES; stepSameDocHash = NO; }
                }
                __block BOOL ok = NO, tabMismatch = NO; __block NSString *nErr = nil;
                __block NSString *prevUrl = expectedUrl ?: @"";
                dispatch_sync(gAEQueue, ^{
                    double nRem = batchDeadline - nowMono();
                    if (nRem <= 0) { nErr = @"BATCH_TIMEOUT"; return; }
                    NSString *curU = aeGetTabPropLockedWithTimeout(w, t, 'pURL', nRem);
                    if (curU.length > 0) prevUrl = curU;
                    if (verifyExpr.length > 0) {
                        if (expectedUrl.length > 0 && ![curU isEqualToString:expectedUrl]) {
                            tabMismatch = YES;
                            return;
                        }
                        if (expectedUrl.length == 0 && needleLower.length > 0 && ![curU.lowercaseString containsString:needleLower]) {
                            tabMismatch = YES;
                            return;
                        }
                    }
                    nRem = batchDeadline - nowMono();
                    if (nRem <= 0) { nErr = @"BATCH_TIMEOUT"; return; }
                    ok = aeSetTabURLLocked(w, t, url, MIN(10.0, nRem), &nErr);
                });
                if (tabMismatch) {
                    invalidateTabCache();
                    return batchFailResult(i, @"Tab identity changed before batch navigate.", 2);
                }
                if (!ok) {
                    return batchFailResult(i, nErr ?: @"navigate failed", 3);
                }
                invalidateTabCache();
                needleLower = nil;
                NSMutableDictionary *entry = [@{@"step": @(i), @"op": op, @"ok": @YES, @"url": url} mutableCopy];
                BOOL expectUrlChange = (prevUrl.length > 0 && ![canonicalizeBrowserUrl(url) isEqualToString:canonicalizeBrowserUrl(prevUrl)]);
                BOOL navRejectBlank = (!stepSameDocHash && ![canonicalizeBrowserUrl(url) isEqualToString:@"about:blank"]);
                if (s[@"verify"]) {
                    double stepLim = s[@"verifyTimeout"] ? [s[@"verifyTimeout"] doubleValue] : 10.0;
                    double dl = MIN(batchDeadline, nowMono() + stepLim);
                    NSString *rawVer = [NSString stringWithFormat:@"%@", s[@"verify"]];
                    // H3 + G7: Require new document (via token) or leaving prevUrl so verify cannot pass prematurely on the old document.
                    NSString *verExpr = (!stepSameDocHash && stepNavTokSet && stepNavTok.length > 0)
                        ? [NSString stringWithFormat:@"(window.__sctlNavTok !== %@ && Boolean(%@))", jsonStringLiteral(stepNavTok), rawVer]
                        : (expectUrlChange
                            ? [NSString stringWithFormat:@"(location.href !== %@ && Boolean(%@))", jsonStringLiteral(prevUrl), rawVer]
                            : rawVer);
                    NSDictionary *vr = waitNavCommitVerifiedWin(&w, t, verExpr, navRejectBlank, dl, 0);
                    entry[@"verified"] = vr[@"ok"];
                    entry[@"verifyMs"] = vr[@"elapsedMs"];
                    if (![vr[@"ok"] boolValue]) {
                        entry[@"ok"] = @NO;
                        [receipt addObject:entry];
                        NSString *reason = (nowMono() >= batchDeadline) ? @"BATCH_TIMEOUT" : ([vr[@"tabChanged"] boolValue] ? @"TAB_CHANGED" : @"VERIFY_TIMEOUT");
                        return [CmdResult rawErr:jsonEncode(@{@"ok": @NO, @"failedStep": @(i), @"reason": reason, @"steps": receipt, @"receipt": receipt}, NO) code:2];
                    }
                }
                BOOL commitWaited = NO;
                if (!s[@"verify"] && hasNextStep && !stepSameDocHash && stepNavTokSet && stepNavTok.length > 0) {
                    // F5 + N-R8-1 + G1: Wait for non-blank document commit on verified window before advancing.
                    NSString *commitExpr = [NSString stringWithFormat:@"window.__sctlNavTok !== %@", jsonStringLiteral(stepNavTok)];
                    NSDictionary *cr = waitNavCommitVerifiedWin(&w, t, commitExpr, navRejectBlank, batchDeadline, 0);
                    if (![cr[@"ok"] boolValue]) {
                        entry[@"ok"] = @NO;
                        [receipt addObject:entry];
                        if ([cr[@"tabChanged"] boolValue] && nowMono() < batchDeadline) {
                            return [CmdResult fail:@"Tab identity changed during batch navigate." code:2];
                        }
                        return makeBatchTimeoutResult(i, receipt);
                    }
                    commitWaited = YES;
                }
                // G4: For pinned active batches, verify window ID, tab count, and that old docId did not move to another tab
                // BEFORE trusting the post-navigation tab or planting a new document ID!
                if (pinnedActiveBatch && (s[@"verify"] != nil || commitWaited || stepSameDocHash)) {
                    BOOL rejectBlank = (!stepSameDocHash && ![canonicalizeBrowserUrl(url) isEqualToString:@"about:blank"]);
                    if (!rebindPinnedTabLoop(t, YES, batchDeadline, rejectBlank, &batchDocId, &verifyExpr, &w)) {
                        invalidateTabCache();
                        return batchFailResult(i, @"Tab identity changed during batch navigate.", 2);
                    }
                    expectedUrl = nil;
                }
                // H3: Strictly bind tab identity to the confirmed destination URL (NEVER prevUrl on A -> B, NEVER widened to origin!)
                __block NSString *postNavUrl = @"";
                if (s[@"verify"] || commitWaited) {
                    if (batchDeadline - nowMono() > 0) {
                        dispatch_sync(gAEQueue, ^{
                            double qRem = batchDeadline - nowMono();
                            if (qRem > 0) postNavUrl = aeGetTabPropLockedWithTimeout(w, t, 'pURL', qRem);
                        });
                    }
                } else {
                    double navEnd = MIN(batchDeadline, nowMono() + 0.5);
                    while (1) {
                        if (navEnd - nowMono() <= 0) break;
                        dispatch_sync(gAEQueue, ^{
                            double qRem = navEnd - nowMono();
                            if (qRem > 0) postNavUrl = aeGetTabPropLockedWithTimeout(w, t, 'pURL', qRem);
                        });
                        if (postNavUrl.length > 0 && (!expectUrlChange || ![postNavUrl isEqualToString:prevUrl])) break;
                        double pRem = navEnd - nowMono();
                        if (pRem <= 0) break;
                        usleep((useconds_t)(MIN(0.020, pRem) * 1e6));
                    }
                }
                BOOL tokenVerified = ((s[@"verify"] != nil || commitWaited) && !stepSameDocHash && stepNavTokSet && stepNavTok.length > 0);
                if (postNavUrl.length > 0 && (tokenVerified || !expectUrlChange || ![postNavUrl isEqualToString:prevUrl])) {
                    if (!pinnedActiveBatch) {
                        expectedUrl = postNavUrl;
                        verifyExpr = buildUrlEqualsExpr(postNavUrl);
                    }
                    entry[@"url"] = postNavUrl;
                } else if (!s[@"verify"] && url.length > 0) {
                    if (!pinnedActiveBatch) {
                        expectedUrl = url;
                        verifyExpr = buildUrlEqualsExpr(url);
                    }
                } else {
                    NSString *reason = (nowMono() >= batchDeadline) ? @"BATCH_TIMEOUT" : @"NAVIGATE_URL_UNCONFIRMED";
                    entry[@"ok"] = @NO;
                    [receipt addObject:entry];
                    return [CmdResult rawErr:jsonEncode(@{@"ok": @NO, @"failedStep": @(i), @"reason": reason, @"steps": receipt, @"receipt": receipt}, NO) code:2];
                }
                if (pinnedActiveBatch) expectedUrl = nil;
                allowNavRebind = YES;
                unconfirmedHistoryLast = NO;
                [receipt addObject:entry];
                pendingNavTok = (!s[@"verify"] && !commitWaited && stepNavTokSet && !stepSameDocHash) ? stepNavTok : nil;
                pendingNavPrevUrl = (!s[@"verify"] && !commitWaited && expectUrlChange && pendingNavTok.length == 0) ? prevUrl : nil;
                pendingNavRejectBlank = (pendingNavTok.length > 0 || pendingNavPrevUrl.length > 0) ? navRejectBlank : NO;
            } else if ([op isEqualToString:@"back"] || [op isEqualToString:@"forward"] || [op isEqualToString:@"reload"]) {
                pendingNavPrevUrl = nil;
                pendingNavTok = nil;
                NSString *reloadTok = nil;
                BOOL hasNextStep = (i + 1 < steps.count);
                NSString *navStmt = [op isEqualToString:@"back"] ? @"history.back();" : ([op isEqualToString:@"forward"] ? @"history.forward();" : @"location.reload();");
                if ([op isEqualToString:@"reload"] && (wantSnapshot || waitExpr.length > 0 || hasNextStep)) {
                    reloadTok = uniqueSentinel(@"BRLD");
                    navStmt = [NSString stringWithFormat:@"window.__sctlNavTok=%@;location.reload();", jsonStringLiteral(reloadTok)];
                }
                // G3: Reuse active tracking on back/forward (which may be same-document hash history); reload always starts fresh.
                NSString *navArm = ([op isEqualToString:@"reload"] || !mixedArmedSettle) ? settleArmJS() : ensureArmJS;
                NSString *js = needBatchSettle
                    ? [NSString stringWithFormat:@"(()=>{%@%@return location.href;})()", navArm, navStmt]
                    : [NSString stringWithFormat:@"%@ location.href", navStmt];
                if (needBatchSettle) mixedArmedSettle = YES;
                NSString *missTok = uniqueSentinel(@"TAB_MISS");
                NSString *vjs = wrapVerifiedRawJS(verifyExpr, missTok, js);
                NSString *u = aeRunJSOnTabSync(w, t, vjs, NO, MIN(10.0, rem), &err, &code);
                while (u && verifyExpr.length > 0 && [u isEqualToString:missTok] && nowMono() < batchDeadline) {
                    if (!rebindPinnedTabLoop(t, allowNavRebind, batchDeadline, YES, &batchDocId, &verifyExpr, &w)) break;
                    expectedUrl = nil;
                    double navRem2 = batchDeadline - nowMono();
                    if (navRem2 <= 0) return makeBatchTimeoutResult(i, receipt);
                    vjs = wrapVerifiedRawJS(verifyExpr, missTok, js);
                    u = aeRunJSOnTabSync(w, t, vjs, NO, MIN(10.0, navRem2), &err, &code);
                }
                if (!u) return batchFailResult(i, err, code);
                if (verifyExpr.length > 0 && [u isEqualToString:missTok]) {
                    invalidateTabCache();
                    return batchFailResult(i, @"Tab identity changed before navigation step.", 2);
                }
                if (reloadTok.length > 0 && hasNextStep) {
                    // F5 + N-R8-1 + G1: Wait for non-blank reload commit on verified window before advancing.
                    NSString *commitExpr = [NSString stringWithFormat:@"window.__sctlNavTok !== %@", jsonStringLiteral(reloadTok)];
                    NSDictionary *rr = waitNavCommitVerifiedWin(&w, t, commitExpr, YES, batchDeadline, 0);
                    if (![rr[@"ok"] boolValue]) {
                        NSString *reason = ([rr[@"tabChanged"] boolValue] && nowMono() < batchDeadline) ? @"TAB_CHANGED" : @"BATCH_TIMEOUT";
                        [receipt addObject:@{@"step": @(i), @"op": op, @"ok": @NO, @"url": u, @"error": reason}];
                        if ([reason isEqualToString:@"TAB_CHANGED"]) {
                            return [CmdResult fail:@"Tab identity changed during batch reload." code:2];
                        }
                        return makeBatchTimeoutResult(i, receipt);
                    }
                    reloadTok = nil;
                    if (pinnedActiveBatch) {
                        // G4: Verify tab identity (wid, tabCount, docId not on another tab) before re-binding after reload.
                        if (!rebindPinnedTabLoop(t, YES, batchDeadline, YES, &batchDocId, &verifyExpr, &w)) {
                            invalidateTabCache();
                            return batchFailResult(i, @"Tab identity changed during batch reload.", 2);
                        }
                        expectedUrl = nil;
                    }
                }
                if (reloadTok.length > 0) {
                    pendingNavTok = reloadTok;
                    pendingNavRejectBlank = !isBlankBrowserUrl(u);
                }
                NSString *reportNavUrl = u;
                if (![op isEqualToString:@"reload"]) {
                    invalidateTabCache();
                    needleLower = nil;
                    // H3: Wait for confirmed post-history URL != u, recomputing remaining deadline INSIDE gAEQueue!
                    double histEnd = MIN(batchDeadline, nowMono() + 1.5);
                    __block NSString *postHistUrl = @"";
                    while (1) {
                        if (histEnd - nowMono() <= 0) break;
                        dispatch_sync(gAEQueue, ^{
                            double qRem = histEnd - nowMono();
                            if (qRem > 0) postHistUrl = aeGetTabPropLockedWithTimeout(w, t, 'pURL', qRem);
                        });
                        if (postHistUrl.length > 0 && ![postHistUrl isEqualToString:u]) break;
                        double hRem = histEnd - nowMono();
                        if (hRem <= 0) break;
                        usleep((useconds_t)(MIN(0.025, hRem) * 1e6));
                    }
                    if (postHistUrl.length > 0 && ![postHistUrl isEqualToString:u]) {
                        reportNavUrl = postHistUrl;
                        if (pinnedActiveBatch) {
                            // G4: Verify tab identity before re-binding after back/forward.
                            BOOL rejectBlank = ![canonicalizeBrowserUrl(postHistUrl) isEqualToString:@"about:blank"];
                            if (!rebindPinnedTabLoop(t, YES, batchDeadline, rejectBlank, &batchDocId, &verifyExpr, &w)) {
                                invalidateTabCache();
                                return batchFailResult(i, @"Tab identity changed during history navigation.", 2);
                            }
                            expectedUrl = nil;
                        } else {
                            expectedUrl = postHistUrl;
                            verifyExpr = buildUrlEqualsExpr(postHistUrl);
                        }
                        unconfirmedHistoryLast = NO;
                    } else if (i + 1 < steps.count) {
                        NSString *reason = (nowMono() >= batchDeadline) ? @"BATCH_TIMEOUT" : @"HISTORY_NAV_UNCONFIRMED";
                        [receipt addObject:@{@"step": @(i), @"op": op, @"ok": @NO, @"url": u, @"error": reason}];
                        return [CmdResult rawErr:jsonEncode(@{@"ok": @NO, @"failedStep": @(i), @"reason": reason, @"steps": receipt, @"receipt": receipt}, NO) code:2];
                    } else if (pinnedActiveBatch) {
                        // G25: Keep the existing document token for pinned batches and allow verified rebind if history commits later.
                        expectedUrl = nil;
                        unconfirmedHistoryLast = NO;
                    } else {
                        expectedUrl = nil;
                        verifyExpr = @"false";
                        unconfirmedHistoryLast = YES;
                    }
                } else {
                    unconfirmedHistoryLast = NO;
                }
                allowNavRebind = YES;
                [receipt addObject:@{@"step": @(i), @"op": op, @"ok": @YES, @"url": reportNavUrl}];
            } else if ([op isEqualToString:@"click"]) {
                BOOL skipIfVer = s[@"skipIfVerified"] != nil ? isStrictJsonTrue(s[@"skipIfVerified"]) : YES;
                double clickRem = batchDeadline - nowMono();
                if (clickRem <= 0) return makeBatchTimeoutResult(i, receipt);
                double clickCallLim = MIN(15.0, clickRem);
                NSString *q = s[@"ref"] ?: s[@"query"] ?: s[@"text"] ?: s[@"selector"] ?: @"";
                BOOL isCss = isStrictJsonTrue(s[@"css"]) || (s[@"selector"] != nil && s[@"ref"] == nil);
                BOOL stepAllow = allowSubmit && isStrictJsonTrue(s[@"allowSubmit"]);
                NSString *fb = s[@"fallback"] ?: @"";
                BOOL fbCss = isStrictJsonTrue(s[@"fallbackCss"]);
                NSMutableDictionary *clickOpts = [@{@"literalText": @(isStrictJsonTrue(s[@"literalText"])), @"strict": @(isStrictJsonTrue(s[@"strict"])), @"heal": @(isStrictJsonTrue(s[@"heal"])), @"doubleClick": @(isStrictJsonTrue(s[@"double"]) || isStrictJsonTrue(s[@"doubleClick"]))} mutableCopy];
                if (s[@"count"] != nil) clickOpts[@"count"] = s[@"count"];
                NSString *baseCall = [NSString stringWithFormat:@"window.__sctl.click(%@, %@, %@, %@, %@, %@)",
                    jsonStringLiteral([NSString stringWithFormat:@"%@", q]), isCss ? @"true" : @"false", stepAllow ? @"true" : @"false",
                    jsonStringLiteral([NSString stringWithFormat:@"%@", fb]), fbCss ? @"true" : @"false",
                    jsonEncode(clickOpts, NO)];
                NSString *call = needBatchSettle
                    ? [NSString stringWithFormat:@"(()=>{%@return %@;})()", mixedArmedSettle ? ensureArmJS : settleArmJS(), baseCall]
                    : baseCall;
                // G30 + G5 + C10: Evaluate skipIfVerified atomically inside the same verified call as click, AND enforce an
                // absolute epoch-ms deadline right after verify so retries after rebind/runtime-init still never click late.
                if (s[@"verify"] && skipIfVer) {
                    long long clickAbsEndMs = (long long)llround(([[NSDate date] timeIntervalSince1970] + clickCallLim) * 1000.0);
                    call = [NSString stringWithFormat:
                        @"(()=>{const _ss=window.__sctl.safeStringify||JSON.stringify;const _dl=%lld;try{if(Boolean(%@))return _ss({ok:true,skipped:true,reason:'ALREADY_VERIFIED'});}catch(e){}if(Date.now()>=_dl)return _ss({ok:false,error:'BATCH_TIMEOUT',reason:'BATCH_TIMEOUT'});return %@;})()",
                        clickAbsEndMs, [NSString stringWithFormat:@"%@", s[@"verify"]], call];
                }
                pendingNavPrevUrl = nil;
                pendingNavTok = nil;
                NSString *raw = evalBatchVerified(call, clickCallLim, NO, &err, &code);
                if (!raw) return batchFailResult(i, err, code);
                id parsedObj = jsonParse(raw);
                if (![parsedObj isKindOfClass:[NSDictionary class]]) return [CmdResult fail:@"Invalid JSON from batch click" code:3];
                NSMutableDictionary *r = [parsedObj mutableCopy];
                if ([r[@"skipped"] boolValue]) {
                    [receipt addObject:@{@"step": @(i), @"op": op, @"ok": @YES, @"skipped": @YES, @"reason": @"ALREADY_VERIFIED"}];
                    continue;
                }
                if ([r[@"reason"] isEqualToString:@"BATCH_TIMEOUT"] || [r[@"error"] isEqualToString:@"BATCH_TIMEOUT"]) {
                    return makeBatchTimeoutResult(i, receipt);
                }
                // C4 + N6: Only mark settle armed when click actually ran (not skipped by skipIfVerified).
                if (needBatchSettle) mixedArmedSettle = YES;
                if ([r[@"ok"] boolValue]) allowNavRebind = YES;
                if ([r[@"ok"] boolValue] && s[@"verify"]) {
                    double stepLim = s[@"verifyTimeout"] ? [s[@"verifyTimeout"] doubleValue] : 5.0;
                    double dl = MIN(batchDeadline, nowMono() + stepLim);
                    NSString *clickVerifyTab = verifyExpr.length > 0
                        ? (needleLower.length > 0 ? [NSString stringWithFormat:@"(location.href.toLowerCase().includes(%@)||document.title.toLowerCase().includes(%@))", jsonStringLiteral(needleLower), jsonStringLiteral(needleLower)] : verifyExpr)
                        : nil;
                    NSString *clickTabVer = clickVerifyTab;
                    NSDictionary *vr = waitPinnedWithRebind(&w, t, &clickTabVer, &batchDocId, YES, nil, nil, nil, [NSString stringWithFormat:@"%@", s[@"verify"]], dl, 0, NULL, NULL);
                    if (pinnedActiveBatch && clickTabVer.length > 0) verifyExpr = clickTabVer;
                    r[@"verified"] = vr[@"ok"];
                    r[@"verifyMs"] = vr[@"elapsedMs"];
                    if (![vr[@"ok"] boolValue]) {
                        r[@"ok"] = @NO;
                        // N1: Check batchDeadline before tabChanged so deadline expiry returns BATCH_TIMEOUT (exit 2).
                        r[@"error"] = (nowMono() >= batchDeadline) ? @"BATCH_TIMEOUT" : ([vr[@"tabChanged"] boolValue] ? @"TAB_CHANGED" : @"VERIFY_TIMEOUT");
                    }
                }
                r[@"step"] = @(i); r[@"op"] = op;
                [receipt addObject:r];
                if (![r[@"ok"] boolValue]) {
                    int rc = ([r[@"blocked"] boolValue] || [r[@"ambiguous"] boolValue]) ? 4 : (([r[@"error"] isEqualToString:@"VERIFY_TIMEOUT"] || [r[@"error"] isEqualToString:@"BATCH_TIMEOUT"] || [r[@"error"] isEqualToString:@"TAB_CHANGED"]) ? 2 : 3);
                    NSMutableDictionary *failObj = [@{@"ok": @NO, @"failedStep": @(i), @"reason": r[@"reason"] ?: r[@"error"] ?: @"STEP_FAILED", @"steps": receipt, @"receipt": receipt} mutableCopy];
                    if ([r[@"blocked"] boolValue]) failObj[@"blocked"] = @YES;
                    if (r[@"clicksDelivered"]) failObj[@"clicksDelivered"] = r[@"clicksDelivered"];
                    if (r[@"pressesDelivered"]) failObj[@"pressesDelivered"] = r[@"pressesDelivered"];
                    if ([r[@"indeterminate"] boolValue] || [r[@"clicksDelivered"] integerValue] > 0 || [r[@"pressesDelivered"] integerValue] > 0) failObj[@"indeterminate"] = @YES;
                    if ([r[@"blocked"] boolValue] && [r[@"reason"] isEqualToString:@"SUBMIT_GUARD"]) {
                        failObj[@"hint"] = @"Pass --allow-submit on CLI AND \"allowSubmit\": true on this step";
                    }
                    return [CmdResult rawErr:jsonEncode(failObj, NO) code:rc];
                }
            } else if ([op isEqualToString:@"fill"]) {
                NSMutableDictionary *files = [NSMutableDictionary dictionary];
                NSDictionary *sFiles = s[@"files"];
                if ([sFiles isKindOfClass:[NSDictionary class]]) {
                    for (NSString *k in sFiles) {
                        NSString *fErr = nil;
                        NSDictionary *fi = readFileBase64([NSString stringWithFormat:@"%@", sFiles[k]], cwd, &fErr);
                        if (!fi) return [CmdResult fail:fErr code:1];
                        files[k] = fi;
                    }
                }
                BOOL hasInlineFillAction = ([s[@"click"] isKindOfClass:[NSString class]] && ((NSString *)s[@"click"]).length > 0) ||
                                           ([s[@"press"] isKindOfClass:[NSString class]] && ((NSString *)s[@"press"]).length > 0);
                NSString *baseCall = nil;
                if (hasInlineFillAction) {
                    NSMutableDictionary *st = [s mutableCopy];
                    st[@"_stepIdx"] = @(i);
                    if (files.count > 0) st[@"_filesData"] = files;
                    baseCall = [NSString stringWithFormat:@"window.__sctl.runDomBatch(%@, %@)",
                        jsonEncode(@[st], NO), allowSubmit ? @"true" : @"false"];
                } else {
                    BOOL stepAllow = allowSubmit && isStrictJsonTrue(s[@"allowSubmit"]);
                    baseCall = [NSString stringWithFormat:@"window.__sctl.fill(%@, %@, %@, %@)",
                        jsonEncode(s[@"values"] ?: @{}, NO), jsonEncode(files, NO), jsonEncode(s[@"checks"] ?: @[], NO), stepAllow ? @"true" : @"false"];
                }
                NSString *call = needBatchSettle
                    ? [NSString stringWithFormat:@"(()=>{%@return %@;})()", mixedArmedSettle ? ensureArmJS : settleArmJS(), baseCall]
                    : baseCall;
                if (needBatchSettle) mixedArmedSettle = YES;
                NSString *raw = evalBatchVerified(call, MIN(15.0, rem), NO, &err, &code);
                if (!raw) return batchFailResult(i, err, code);
                id parsedObj = jsonParse(raw);
                if (![parsedObj isKindOfClass:[NSDictionary class]]) return [CmdResult fail:@"Invalid JSON from batch fill" code:3];
                NSDictionary *batchWrap = hasInlineFillAction ? (NSDictionary *)parsedObj : nil;
                NSMutableDictionary *r = nil;
                if (hasInlineFillAction) {
                    NSArray *subRec = [batchWrap[@"receipt"] isKindOfClass:[NSArray class]] ? batchWrap[@"receipt"] : nil;
                    if (subRec.count > 0 && [subRec.firstObject isKindOfClass:[NSDictionary class]]) {
                        r = [subRec.firstObject mutableCopy];
                    } else {
                        r = [batchWrap mutableCopy];
                    }
                } else {
                    r = [parsedObj mutableCopy];
                }
                if ([r[@"ok"] boolValue]) allowNavRebind = YES;
                if ([r[@"ok"] boolValue] && s[@"verify"]) {
                    double stepLim = s[@"verifyTimeout"] ? [s[@"verifyTimeout"] doubleValue] : 5.0;
                    double dl = MIN(batchDeadline, nowMono() + stepLim);
                    NSDictionary *vr = waitPinnedWithRebind(&w, t, &verifyExpr, &batchDocId, YES, nil, nil, nil, [NSString stringWithFormat:@"%@", s[@"verify"]], dl, 0, NULL, NULL);
                    r[@"verified"] = vr[@"ok"];
                    r[@"verifyMs"] = vr[@"elapsedMs"];
                    if (![vr[@"ok"] boolValue]) {
                        NSString *reason = (nowMono() >= batchDeadline) ? @"BATCH_TIMEOUT" : ([vr[@"tabChanged"] boolValue] ? @"TAB_CHANGED" : @"VERIFY_TIMEOUT");
                        r[@"ok"] = @NO; r[@"error"] = reason;
                        r[@"step"] = @(i); r[@"op"] = op;
                        [receipt addObject:r];
                        return [CmdResult rawErr:jsonEncode(@{@"ok": @NO, @"failedStep": @(i), @"reason": reason, @"steps": receipt, @"receipt": receipt}, NO) code:2];
                    }
                }
                r[@"step"] = @(i); r[@"op"] = op;
                [receipt addObject:r];
                if (![r[@"ok"] boolValue]) {
                    int rc = (batchWrap && batchWrap[@"exitCode"]) ? [batchWrap[@"exitCode"] intValue] : (([r[@"blocked"] boolValue] || [r[@"ambiguous"] boolValue]) ? 4 : 3);
                    NSMutableDictionary *failObj = [@{@"ok": @NO, @"failedStep": @(i), @"steps": receipt, @"receipt": receipt} mutableCopy];
                    id errVal = (batchWrap && batchWrap[@"error"]) ? batchWrap[@"error"] : r[@"error"];
                    if (errVal) failObj[@"error"] = errVal;
                    if ([r[@"blocked"] boolValue] || [batchWrap[@"blocked"] boolValue]) failObj[@"blocked"] = @YES;
                    id reasonVal = (batchWrap && batchWrap[@"reason"]) ? batchWrap[@"reason"] : r[@"reason"];
                    if (reasonVal) failObj[@"reason"] = reasonVal;
                    id hintVal = (batchWrap && batchWrap[@"hint"]) ? batchWrap[@"hint"] : nil;
                    if (hintVal) failObj[@"hint"] = hintVal;
                    else if ([failObj[@"blocked"] boolValue] && [failObj[@"reason"] isEqualToString:@"SUBMIT_GUARD"]) {
                        failObj[@"hint"] = @"Pass --allow-submit on CLI AND \"allowSubmit\": true on this step";
                    }
                    return [CmdResult rawErr:jsonEncode(failObj, NO) code:rc];
                }
                if (!s[@"verify"] && i + 1 < steps.count && fillResultHasUnverified(r)) {
                    NSString *nextOp = [steps[i + 1][@"op"] isKindOfClass:[NSString class]] ? steps[i + 1][@"op"] : @"";
                    if (![nextOp isEqualToString:@"wait"]) {
                        return [CmdResult rawErr:jsonEncode(@{@"ok": @NO, @"error": @"UNVERIFIED_ASYNC_CHECK", @"failedStep": @(i), @"steps": receipt, @"receipt": receipt}, NO) code:3];
                    }
                }
            } else if ([op isEqualToString:@"select"]) {
                NSString *ctrl = s[@"ref"] ?: s[@"target"] ?: s[@"selector"] ?: @"";
                BOOL isCss = isStrictJsonTrue(s[@"css"]) || (s[@"selector"] != nil && s[@"ref"] == nil);
                BOOL stepAllow = allowSubmit && isStrictJsonTrue(s[@"allowSubmit"]);
                double wms = s[@"waitMs"] ? [s[@"waitMs"] doubleValue] : 600.0;
                double pollDl = MIN(batchDeadline, nowMono() + (wms / 1000.0));
                int selArmMode = needBatchSettle ? (mixedArmedSettle ? 2 : 1) : 0;
                if (needBatchSettle) mixedArmedSettle = YES;
                BOOL selInitialShifted = NO;
                NSDictionary *res = runSelectOnTabEx(w, t, verifyExpr, [NSString stringWithFormat:@"%@", ctrl], isCss, [NSString stringWithFormat:@"%@", s[@"value"] ?: @""], NO, stepAllow, selArmMode, batchDeadline, pollDl, &err, &code, &selInitialShifted);
                while (!res && selInitialShifted && nowMono() < batchDeadline) {
                    if (!rebindPinnedTabLoop(t, allowNavRebind, batchDeadline, YES, &batchDocId, &verifyExpr, &w)) break;
                    expectedUrl = nil;
                    if (batchDeadline - nowMono() <= 0) return makeBatchTimeoutResult(i, receipt);
                    selInitialShifted = NO;
                    res = runSelectOnTabEx(w, t, verifyExpr, [NSString stringWithFormat:@"%@", ctrl], isCss, [NSString stringWithFormat:@"%@", s[@"value"] ?: @""], NO, stepAllow, selArmMode, batchDeadline, pollDl, &err, &code, &selInitialShifted);
                }
                if (!res) return batchFailResult(i, err, code);
                NSMutableDictionary *r = [res mutableCopy];
                if ([r[@"ok"] boolValue]) allowNavRebind = YES;
                r[@"step"] = @(i); r[@"op"] = op;
                [receipt addObject:r];
                if (![r[@"ok"] boolValue]) {
                    int rc = [r[@"blocked"] boolValue] ? 4 : ((nowMono() >= batchDeadline) ? 2 : 3);
                    NSString *reason = (nowMono() >= batchDeadline) ? @"BATCH_TIMEOUT" : (r[@"reason"] ?: r[@"error"] ?: @"SELECT_FAILED");
                    NSMutableDictionary *failObj = [@{@"ok": @NO, @"failedStep": @(i), @"reason": reason, @"steps": receipt, @"receipt": receipt} mutableCopy];
                    if ([r[@"blocked"] boolValue]) failObj[@"blocked"] = @YES;
                    if (r[@"clicksDelivered"]) failObj[@"clicksDelivered"] = r[@"clicksDelivered"];
                    if (r[@"pressesDelivered"]) failObj[@"pressesDelivered"] = r[@"pressesDelivered"];
                    if ([r[@"indeterminate"] boolValue] || [r[@"clicksDelivered"] integerValue] > 0 || [r[@"pressesDelivered"] integerValue] > 0) failObj[@"indeterminate"] = @YES;
                    if ([r[@"blocked"] boolValue] && [r[@"reason"] isEqualToString:@"SUBMIT_GUARD"]) {
                        failObj[@"hint"] = @"Pass --allow-submit on CLI AND \"allowSubmit\": true on this step";
                    }
                    return [CmdResult rawErr:jsonEncode(failObj, NO) code:rc];
                }
            } else if ([op isEqualToString:@"press"]) {
                BOOL stepAllow = allowSubmit && isStrictJsonTrue(s[@"allowSubmit"]);
                NSInteger pressCnt = s[@"count"] != nil ? [(NSNumber *)s[@"count"] integerValue] : 1;
                NSString *baseCall = [NSString stringWithFormat:@"window.__sctl.press(%@, %@, %@, %@, %ld)",
                    jsonStringLiteral([NSString stringWithFormat:@"%@", s[@"key"] ?: @""]),
                    jsonStringLiteral([NSString stringWithFormat:@"%@", s[@"ref"] ?: s[@"selector"] ?: @""]),
                    jsonEncode(s[@"modifiers"] ?: @{}, NO),
                    stepAllow ? @"true" : @"false",
                    (long)pressCnt];
                NSString *call = needBatchSettle
                    ? [NSString stringWithFormat:@"(()=>{%@return %@;})()", mixedArmedSettle ? ensureArmJS : settleArmJS(), baseCall]
                    : baseCall;
                if (needBatchSettle) mixedArmedSettle = YES;
                pendingNavPrevUrl = nil;
                pendingNavTok = nil;
                NSString *raw = evalBatchVerified(call, MIN(15.0, rem), NO, &err, &code);
                if (!raw) return batchFailResult(i, err, code);
                id parsedObj = jsonParse(raw);
                if (![parsedObj isKindOfClass:[NSDictionary class]]) return [CmdResult fail:@"Invalid JSON from batch press" code:3];
                NSMutableDictionary *r = [parsedObj mutableCopy];
                if ([r[@"ok"] boolValue]) allowNavRebind = YES;
                r[@"step"] = @(i); r[@"op"] = op;
                [receipt addObject:r];
                if (![r[@"ok"] boolValue]) {
                    NSMutableDictionary *failObj = [@{@"ok": @NO, @"failedStep": @(i), @"steps": receipt, @"receipt": receipt} mutableCopy];
                    if (r[@"error"]) failObj[@"error"] = r[@"error"];
                    if ([r[@"blocked"] boolValue]) failObj[@"blocked"] = @YES;
                    if (r[@"reason"]) failObj[@"reason"] = r[@"reason"];
                    if (r[@"pressesDelivered"]) failObj[@"pressesDelivered"] = r[@"pressesDelivered"];
                    if ([r[@"indeterminate"] boolValue] || [r[@"pressesDelivered"] integerValue] > 0) failObj[@"indeterminate"] = @YES;
                    if ([r[@"blocked"] boolValue] && [r[@"reason"] isEqualToString:@"SUBMIT_GUARD"]) {
                        failObj[@"hint"] = @"Pass --allow-submit on CLI AND \"allowSubmit\": true on this step";
                    }
                    return [CmdResult rawErr:jsonEncode(failObj, NO) code:[r[@"blocked"] boolValue] ? 4 : 3];
                }
            } else if ([op isEqualToString:@"scroll"]) {
                NSString *baseCall = [NSString stringWithFormat:@"window.__sctl.scroll(%@, %ld)",
                    jsonStringLiteral([NSString stringWithFormat:@"%@", s[@"ref"] ?: s[@"target"] ?: s[@"dir"] ?: @"down"]),
                    (long)(s[@"px"] ? [s[@"px"] integerValue] : 600)];
                NSString *call = needBatchSettle
                    ? [NSString stringWithFormat:@"(()=>{%@return %@;})()", mixedArmedSettle ? ensureArmJS : settleArmJS(), baseCall]
                    : baseCall;
                if (needBatchSettle) mixedArmedSettle = YES;
                NSString *raw = evalBatchVerified(call, MIN(15.0, rem), NO, &err, &code);
                if (!raw) return batchFailResult(i, err, code);
                id parsedObj = jsonParse(raw);
                if (![parsedObj isKindOfClass:[NSDictionary class]]) return [CmdResult fail:@"Invalid JSON from batch scroll" code:3];
                NSMutableDictionary *r = [parsedObj mutableCopy];
                r[@"step"] = @(i); r[@"op"] = op;
                if (r[@"ok"] == nil) r[@"ok"] = @YES;
                [receipt addObject:r];
                if (![r[@"ok"] boolValue]) {
                    return [CmdResult rawErr:jsonEncode(@{@"ok": @NO, @"failedStep": @(i), @"steps": receipt, @"receipt": receipt}, NO) code:3];
                }
            } else if ([op isEqualToString:@"upload"]) {
                NSString *fErr = nil;
                NSDictionary *fi = readFileBase64([NSString stringWithFormat:@"%@", s[@"path"] ?: @""], cwd, &fErr);
                if (!fi) return [CmdResult fail:fErr code:1];
                NSString *baseCall = [NSString stringWithFormat:@"window.__sctl.upload(%@, %@)",
                    jsonStringLiteral([NSString stringWithFormat:@"%@", s[@"ref"] ?: s[@"selector"] ?: @"input[type=\"file\"]"]), jsonEncode(fi, NO)];
                NSString *call = needBatchSettle
                    ? [NSString stringWithFormat:@"(()=>{%@return %@;})()", mixedArmedSettle ? ensureArmJS : settleArmJS(), baseCall]
                    : baseCall;
                if (needBatchSettle) mixedArmedSettle = YES;
                NSString *raw = evalBatchVerified(call, MIN(15.0, rem), NO, &err, &code);
                if (!raw) return batchFailResult(i, err, code);
                id parsedObj = jsonParse(raw);
                if (![parsedObj isKindOfClass:[NSDictionary class]]) return [CmdResult fail:@"Invalid JSON from batch upload" code:3];
                NSMutableDictionary *r = [parsedObj mutableCopy];
                if ([r[@"ok"] boolValue]) allowNavRebind = YES;
                r[@"step"] = @(i); r[@"op"] = op;
                [receipt addObject:r];
                if (![r[@"ok"] boolValue]) {
                    return [CmdResult rawErr:jsonEncode(@{@"ok": @NO, @"failedStep": @(i), @"steps": receipt, @"receipt": receipt}, NO) code:3];
                }
            } else if ([op isEqualToString:@"wait"]) {
                double stepLim = s[@"timeout"] ? [s[@"timeout"] doubleValue] : 15.0;
                double dl = MIN(batchDeadline, nowMono() + stepLim);
                NSString *updVerify = nil, *updUrl = nil;
                // C1 + G11: Always allow verified same-tab rebind during read-only `wait`, but keep mutation identity
                // (`verifyExpr`/`batchDocId`) isolated when `allowNavRebind == NO` so an external nav cannot move a later click.
                NSDictionary *vr = (pinnedActiveBatch && !allowNavRebind)
                    ? waitPinnedWithRebind(&w, t, &readVerifyExpr, &readDocId, YES, expectedUrl, needleLower, batchMatchType, [NSString stringWithFormat:@"%@", s[@"expr"] ?: @"true"], dl, s[@"interval"] ? [s[@"interval"] doubleValue] : 0, &updVerify, &updUrl)
                    : waitPinnedWithRebind(&w, t, &verifyExpr, &batchDocId, YES, expectedUrl, needleLower, batchMatchType, [NSString stringWithFormat:@"%@", s[@"expr"] ?: @"true"], dl, s[@"interval"] ? [s[@"interval"] doubleValue] : 0, &updVerify, &updUrl);
                if ([vr[@"ok"] boolValue]) {
                    if (updVerify.length > 0 && !pinnedActiveBatch) verifyExpr = updVerify;
                    if (updUrl.length > 0 && !pinnedActiveBatch) expectedUrl = updUrl;
                }
                NSMutableDictionary *r = [vr mutableCopy];
                r[@"step"] = @(i); r[@"op"] = op;
                [receipt addObject:r];
                if (![r[@"ok"] boolValue]) {
                    NSString *reason = (nowMono() >= batchDeadline) ? @"BATCH_TIMEOUT" : ([r[@"tabChanged"] boolValue] ? @"TAB_CHANGED" : @"WAIT_TIMEOUT");
                    return [CmdResult rawErr:jsonEncode(@{@"ok": @NO, @"failedStep": @(i), @"reason": reason, @"steps": receipt, @"receipt": receipt}, NO) code:2];
                }
            } else if ([op isEqualToString:@"net"]) {
                NSString *action = [NSString stringWithFormat:@"%@", s[@"action"] ?: @"read"];
                BOOL netReadOnly = batchNetStepIsReadOnly(s);
                NSDictionary *opts = @{
                    @"max": s[@"max"] ?: @200,
                    @"captureBodies": @(isStrictJsonTrue(s[@"captureBodies"])),
                    @"filter": s[@"filter"] ?: @"",
                    @"clear": @(isStrictJsonTrue(s[@"clear"])),
                };
                NSString *call = [NSString stringWithFormat:@"window.__sctl.net(%@, %@)", jsonStringLiteral(action), jsonEncode(opts, NO)];
                // G13 + C13: Only read without clear is read-only; mutating net steps gate on allowNavRebind without enabling it.
                NSString *raw = evalBatchVerified(call, MIN(15.0, rem), netReadOnly, &err, &code);
                if (!raw) return batchFailResult(i, err, code);
                id parsedObj = jsonParse(raw);
                if (![parsedObj isKindOfClass:[NSDictionary class]]) return [CmdResult fail:@"Invalid JSON from batch net" code:3];
                NSMutableDictionary *r = [parsedObj mutableCopy];
                r[@"step"] = @(i); r[@"op"] = op;
                if (r[@"ok"] == nil) r[@"ok"] = @YES;
                [receipt addObject:r];
                if (![r[@"ok"] boolValue]) {
                    return [CmdResult rawErr:jsonEncode(@{@"ok": @NO, @"failedStep": @(i), @"steps": receipt, @"receipt": receipt}, NO) code:1];
                }
            } else if ([op isEqualToString:@"eval"]) {
                NSString *missTok = uniqueSentinel(@"TAB_MISS");
                NSString *userJs = [NSString stringWithFormat:@"%@", s[@"js"] ?: @""];
                if (needBatchSettle) {
                    NSString *arm = mixedArmedSettle ? ensureArmJS : settleArmJS();
                    NSString *strictLead = startsWithStrictDirective(userJs) ? @"'use strict';\n" : @"";
                    // G3: Isolate user eval in its own lexical block so top-level const/let (e.g. const {setTimeout}=window) cannot TDZ-shadow arm code.
                    userJs = [NSString stringWithFormat:@"%@%@\n{\n%@\n}", strictLead, arm, userJs];
                    mixedArmedSettle = YES;
                }
                NSString *vjs = wrapVerifiedRawJS(verifyExpr, missTok, userJs);
                NSString *v = aeRunJSOnTabSync(w, t, vjs, NO, MIN(20.0, rem), &err, &code);
                while (v && verifyExpr.length > 0 && [v isEqualToString:missTok] && nowMono() < batchDeadline) {
                    if (!rebindPinnedTabLoop(t, allowNavRebind, batchDeadline, YES, &batchDocId, &verifyExpr, &w)) break;
                    expectedUrl = nil;
                    double evalRem2 = batchDeadline - nowMono();
                    if (evalRem2 <= 0) return makeBatchTimeoutResult(i, receipt);
                    vjs = wrapVerifiedRawJS(verifyExpr, missTok, userJs);
                    v = aeRunJSOnTabSync(w, t, vjs, NO, MIN(20.0, evalRem2), &err, &code);
                }
                if (!v) return batchFailResult(i, err, code);
                if (verifyExpr.length > 0 && [v isEqualToString:missTok]) {
                    invalidateTabCache();
                    return batchFailResult(i, @"Tab identity changed before batch eval.", 2);
                }
                allowNavRebind = YES;
                [receipt addObject:@{@"step": @(i), @"op": op, @"ok": @YES, @"value": v}];
            } else if ([op isEqualToString:@"read"]) {
                NSInteger readMax = isStrictJsonNumber(s[@"max"] ?: s[@"maxText"]) ? [(NSNumber *)(s[@"max"] ?: s[@"maxText"]) integerValue] : 12000;
                NSString *call = buildReadCallJSFromDict(s, readMax);
                NSString *raw = evalBatchVerified(call, MIN(15.0, rem), YES, &err, &code);
                if (!raw) return batchFailResult(i, err, code);
                id parsedObj = jsonParse(raw);
                if (![parsedObj isKindOfClass:[NSDictionary class]]) return [CmdResult fail:@"Invalid JSON from batch read" code:3];
                NSMutableDictionary *r = [parsedObj mutableCopy];
                r[@"step"] = @(i); r[@"op"] = op;
                if (r[@"ok"] == nil) r[@"ok"] = @YES;
                [receipt addObject:r];
                if (![r[@"ok"] boolValue]) {
                    return [CmdResult rawErr:jsonEncode(@{@"ok": @NO, @"failedStep": @(i), @"steps": receipt, @"receipt": receipt}, NO) code:3];
                }
            } else if ([op isEqualToString:@"snapshot"]) {
                NSString *call = buildSnapCallJSFromDict(s, YES);
                NSString *raw = evalBatchVerified(call, MIN(15.0, rem), YES, &err, &code);
                if (!raw) return batchFailResult(i, err, code);
                id parsedObj = jsonParse(raw);
                if (![parsedObj isKindOfClass:[NSDictionary class]]) return [CmdResult fail:@"Invalid JSON from batch snapshot" code:3];
                NSMutableDictionary *r = [parsedObj mutableCopy];
                r[@"step"] = @(i); r[@"op"] = op;
                if (r[@"ok"] == nil) r[@"ok"] = @YES;
                [receipt addObject:r];
                if (![r[@"ok"] boolValue]) {
                    return [CmdResult rawErr:jsonEncode(@{@"ok": @NO, @"failedStep": @(i), @"steps": receipt, @"receipt": receipt}, NO) code:3];
                }
            }
        }
        __block int reportTab = t > 0 ? t : 1;
        if (t <= 0) dispatch_sync(gAEQueue, ^{ double qRem = batchDeadline - nowMono(); if (qRem > 0) { int ct = aeGetCurrentTabIndexForWindowLockedWithTimeout(w, qRem); if (ct > 0) reportTab = ct; } });
        NSMutableDictionary *resp = [@{@"ok": @YES, @"window": @(w), @"tab": @(reportTab), @"steps": receipt} mutableCopy];
        NSMutableArray<NSString *> *navGuardParts = [NSMutableArray array];
        if (pendingNavPrevUrl.length > 0) {
            [navGuardParts addObject:[NSString stringWithFormat:@"location.href !== %@", jsonStringLiteral(pendingNavPrevUrl)]];
        }
        if (pendingNavTok.length > 0) {
            [navGuardParts addObject:[NSString stringWithFormat:@"window.__sctlNavTok !== %@", jsonStringLiteral(pendingNavTok)]];
        }
        NSString *pendingNavGuard = navGuardParts.count > 0 ? [navGuardParts componentsJoinedByString:@" && "] : nil;
        // C2 + C21 + C23 + G4 + G11 + G14: Preserve token verification for pinned batches (using read-lane identity if
        // no mutation ran), preserve matchType for read-only needle batches, and re-verify docId via rebindPinnedTabLoop
        // after pendingNavGuard commits so reordered tabs never pass trailing wait/snapshot.
        NSString *trailDocId = (pinnedActiveBatch && !allowNavRebind) ? readDocId : batchDocId;
        NSString *trailVerify = nil;
        if (pendingNavGuard.length == 0 && !unconfirmedHistoryLast) {
            if (pinnedActiveBatch) trailVerify = allowNavRebind ? verifyExpr : readVerifyExpr;
            else if (!batchMutating && needleLower.length > 0) {
                trailVerify = buildTabVerifyExpr(needleLower, batchMatchType ?: @"url", nil, NO);
            } else if (!batchMutating) {
                trailVerify = verifyExpr;
            }
        }
        if (waitExpr.length > 0) {
            if (!refreshPinnedWin(reportTab, trailVerify.length == 0, batchDeadline, &w)) {
                invalidateTabCache();
                if (nowMono() >= batchDeadline) return makeBatchTimeoutResult(steps.count, receipt);
                return [CmdResult fail:@"Tab identity changed during batch." code:2];
            }
            resp[@"window"] = @(w);
            NSString *effWaitExpr = pendingNavGuard.length > 0
                ? [NSString stringWithFormat:@"(%@ && document.readyState === 'complete' && Boolean(%@))", pendingNavGuard, waitExpr]
                : waitExpr;
            BOOL trailNeedleReadOnly = (!pinnedActiveBatch && !batchMutating && needleLower.length > 0 && pendingNavGuard.length == 0);
            NSDictionary *vr = (pendingNavGuard.length > 0 && trailVerify.length == 0)
                ? waitNavCommitVerifiedWin(&w, reportTab, effWaitExpr, pendingNavRejectBlank, batchDeadline, 0)
                : waitPinnedWithRebind(&w, reportTab, &trailVerify, &trailDocId, YES,
                    trailNeedleReadOnly ? expectedUrl : nil,
                    trailNeedleReadOnly ? needleLower : nil,
                    trailNeedleReadOnly ? batchMatchType : nil,
                    effWaitExpr, batchDeadline, 0, NULL, NULL);
            if (pinnedActiveBatch && [vr[@"ok"] boolValue] && pendingNavGuard.length > 0) {
                // G4 + N2: Verify wid, tabCount, and aeDocIdExistsInOtherTab before trusting the post-navigation tab.
                if (!rebindPinnedTabLoop(reportTab, YES, batchDeadline, NO, &trailDocId, &trailVerify, &w)) {
                    invalidateTabCache();
                    if (nowMono() >= batchDeadline) return makeBatchTimeoutResult(steps.count, receipt);
                    resp[@"ok"] = @NO;
                    resp[@"verified"] = @NO;
                    resp[@"settled"] = @NO;
                    resp[@"reason"] = @"TAB_CHANGED";
                    return [CmdResult rawErr:jsonEncode(resp, NO) code:2];
                }
                pendingNavGuard = nil;
            }
            resp[@"window"] = @(w);
            resp[@"verified"] = vr[@"ok"];
            resp[@"settled"] = vr[@"ok"];
            resp[@"waitedMs"] = vr[@"elapsedMs"] ?: @0;
            resp[@"settleMs"] = vr[@"elapsedMs"] ?: @0;
            if (![vr[@"ok"] boolValue]) {
                resp[@"ok"] = @NO;
                if ([vr[@"tabChanged"] boolValue] && nowMono() < batchDeadline) {
                    resp[@"reason"] = @"TAB_CHANGED";
                } else {
                    resp[@"timeout"] = @YES;
                    // G7: Include structured BATCH_TIMEOUT fields when batchDeadline expired during --wait-until.
                    if (nowMono() >= batchDeadline) {
                        resp[@"reason"] = @"BATCH_TIMEOUT";
                        resp[@"failedStep"] = @(steps.count);
                        resp[@"receipt"] = receipt;
                    }
                }
                return [CmdResult rawErr:jsonEncode(resp, NO) code:2];
            }
        }
        if (wantSnapshot) {
            if (!refreshPinnedWin(reportTab, trailVerify.length == 0, batchDeadline, &w)) {
                invalidateTabCache();
                if (nowMono() >= batchDeadline) return makeBatchTimeoutResult(steps.count, receipt);
                return [CmdResult fail:@"Tab identity changed during batch." code:2];
            }
            resp[@"window"] = @(w);
            double remSnap = batchDeadline - nowMono();
            if (remSnap <= 0) return makeBatchTimeoutResult(steps.count, receipt);
            BOOL navGuardSatisfied = (pendingNavGuard.length == 0);
            if (needBatchSettle) {
                if (!mixedArmedSettle) {
                    NSString *aErr = nil; int aCode = 0;
                    // C21: never wipe window.__sctlLeaving if an earlier step started a navigation that has not committed yet.
                    NSString *safeArm = [NSString stringWithFormat:@"if(!window.__sctlLeaving){%@}", settleArmJS()];
                    (void)aeRunJSOnTabSync(w, reportTab, safeArm, NO, MIN(5.0, remSnap), &aErr, &aCode);
                }
                NSString *trailSettle = pendingNavGuard.length > 0
                    ? [NSString stringWithFormat:@"(%@ && Boolean(%@))", pendingNavGuard, settleExprJS()]
                    : settleExprJS();
                double settleDl = MIN(batchDeadline, nowMono() + SETTLE_MAX_SEC);
                NSDictionary *sr = (pendingNavGuard.length > 0 && trailVerify.length == 0)
                    ? waitNavCommitVerifiedWin(&w, reportTab, trailSettle, pendingNavRejectBlank, settleDl, 0.008)
                    : waitPinnedWithRebind(&w, reportTab, &trailVerify, &trailDocId, YES, nil, nil, nil, trailSettle, settleDl, 0.008, NULL, NULL);
                if ([sr[@"ok"] boolValue]) navGuardSatisfied = YES;
                resp[@"window"] = @(w);
                resp[@"settled"] = sr[@"ok"];
                resp[@"settleMs"] = sr[@"elapsedMs"] ?: @0;
            } else if (waitExpr.length == 0) {
                resp[@"settled"] = @YES;
                resp[@"settleMs"] = @0;
            }
            // G4 + C3 + N-R8-1 + G1: If pendingNavGuard has not yet committed, require non-blank commit on the verified window
            // within batchDeadline BEFORE rebinding/snapshotting. On needBatchSettle (after 2s settle timeout), require commit only
            // (so a hanging subresource still yields an [unsettled] snapshot); non-settle keeps readyState==='complete'.
            if (pendingNavGuard.length > 0 && !navGuardSatisfied) {
                NSString *loadGuard = needBatchSettle
                    ? pendingNavGuard
                    : [NSString stringWithFormat:@"(%@ && document.readyState === 'complete')", pendingNavGuard];
                NSDictionary *lr = waitNavCommitVerifiedWin(&w, reportTab, loadGuard, pendingNavRejectBlank, batchDeadline, 0);
                if (![lr[@"ok"] boolValue]) {
                    if ([lr[@"tabChanged"] boolValue] && nowMono() < batchDeadline) {
                        invalidateTabCache();
                        return [CmdResult fail:@"Tab identity changed before batch snapshot." code:2];
                    }
                    return makeBatchTimeoutResult(steps.count, receipt);
                }
            }
            if (pinnedActiveBatch && pendingNavGuard.length > 0) {
                // G4 + N2: Verify tab identity (wid, tabCount, aeDocIdExistsInOtherTab) and bind trailVerify before snapshot.
                if (!rebindPinnedTabLoop(reportTab, YES, batchDeadline, NO, &trailDocId, &trailVerify, &w)) {
                    invalidateTabCache();
                    return batchFailResult(steps.count, @"Tab identity changed before batch snapshot.", 2);
                }
                pendingNavGuard = nil;
                resp[@"window"] = @(w);
            }
            if (!refreshPinnedWin(reportTab, trailVerify.length == 0, batchDeadline, &w)) {
                invalidateTabCache();
                if (nowMono() >= batchDeadline) return makeBatchTimeoutResult(steps.count, receipt);
                return [CmdResult fail:@"Tab identity changed before batch snapshot." code:2];
            }
            resp[@"window"] = @(w);
            double snapRem = batchDeadline - nowMono();
            if (snapRem <= 0) return makeBatchTimeoutResult(steps.count, receipt);
            NSString *sErr = nil; int sCode = 0; BOOL snapShifted = NO;
            NSString *sRaw = evalRuntimeOnVerifiedTabEx(w, reportTab, trailVerify, snapshotCallJS(vals, bools), NO, MIN(10.0, snapRem), &sErr, &sCode, &snapShifted);
            while (!sRaw && snapShifted && nowMono() < batchDeadline) {
                if (rebindPinnedTabLoop(reportTab, YES, batchDeadline, YES, &trailDocId, &trailVerify, &w)) {
                    resp[@"window"] = @(w);
                    double snapRem2 = batchDeadline - nowMono();
                    if (snapRem2 <= 0) break;
                    snapShifted = NO;
                    sRaw = evalRuntimeOnVerifiedTabEx(w, reportTab, trailVerify, snapshotCallJS(vals, bools), NO, MIN(10.0, snapRem2), &sErr, &sCode, &snapShifted);
                } else {
                    break;
                }
            }
            if (!sRaw && nowMono() >= batchDeadline) return makeBatchTimeoutResult(steps.count, receipt);
            if (!sRaw && snapShifted) {
                return [CmdResult fail:@"Tab identity changed before batch snapshot." code:2];
            }
            NSDictionary *snap = sRaw ? jsonParse(sRaw) : nil;
            if ([snap isKindOfClass:[NSDictionary class]]) {
                if (compact && !batchHasDataStep && [snap[@"compact"] isKindOfClass:[NSString class]]) {
                    NSString *ct = (NSString *)snap[@"compact"];
                    NSMutableArray<NSString *> *tags = [NSMutableArray array];
                    if (![resp[@"settled"] boolValue]) [tags addObject:@"[unsettled]"];
                    if (receiptHasUnverified(receipt)) [tags addObject:@"[unverified-async-check]"];
                    if (tags.count > 0) ct = [NSString stringWithFormat:@"%@\n%@", [tags componentsJoinedByString:@" "], ct];
                    return [CmdResult ok:ct];
                }
                resp[@"snapshot"] = snap;
            } else {
                if (nowMono() >= batchDeadline) return makeBatchTimeoutResult(steps.count, receipt);
                resp[@"snapshot"] = [NSNull null];
                resp[@"snapshotError"] = sErr ?: @"Invalid JSON from snapshot";
            }
        }
        return [CmdResult ok:jsonEncode(resp, YES)];
    }

    if ([cmd isEqualToString:@"parallel"]) {
        NSMutableSet *bools = [NSMutableSet set];
        NSMutableDictionary *vals = [NSMutableDictionary dictionary];
        NSString *argErr = nil;
        NSMutableArray *pos = parseCmdArgs(args, 1, [NSSet setWithArray:@[@"--allow-submit"]],
            [NSSet setWithArray:@[@"--timeout"]], YES, bools, vals, nil, &argErr);
        if (!pos) return [CmdResult fail:argErr code:1];
        if (pos.count < 1) return [CmdResult fail:@"Usage: safari-ctl parallel <json|@file|-> [--allow-submit] [--timeout SEC] (tasks are independent; use batch or fill+click for dependent steps; submits need both --allow-submit and task allowSubmit:true)" code:1];
        BOOL allowSubmit = [bools containsObject:@"--allow-submit"];
        double timeoutSec = 60.0;
        if (vals[@"--timeout"]) {
            double v = [vals[@"--timeout"] doubleValue];
            if (!(v > 0)) return [CmdResult fail:[NSString stringWithFormat:@"--timeout needs positive seconds, got \"%@\"", vals[@"--timeout"]] code:1];
            timeoutSec = v;
        }
        NSString *pErr = nil;
        NSString *payload = resolvePayload(pos[0], cwd, stdinData, &pErr);
        if (!payload) return [CmdResult fail:pErr code:1];
        id parsed = jsonParse(payload);
        if (![parsed isKindOfClass:[NSArray class]] || [(NSArray *)parsed count] == 0) {
            return [CmdResult fail:@"parallel payload must be a non-empty JSON array of task objects." code:1];
        }
        NSArray *tasks = (NSArray *)parsed;
        if (tasks.count > 64) {
            return [CmdResult fail:[NSString stringWithFormat:@"parallel supports at most 64 tasks per call (got %lu).", (unsigned long)tasks.count] code:1];
        }

        // Upfront validation of every task before touching any tab.
        NSSet *validOps = [NSSet setWithArray:@[@"read", @"snapshot", @"eval", @"click", @"fill", @"batch"]];
        BOOL needTitles = NO;
        for (NSUInteger i = 0; i < tasks.count; i++) {
            id obj = tasks[i];
            if (![obj isKindOfClass:[NSDictionary class]]) {
                return [CmdResult fail:[NSString stringWithFormat:@"parallel task %lu must be a JSON object.", (unsigned long)i] code:1];
            }
            NSDictionary *t = (NSDictionary *)obj;
            if (t[@"target"] != nil && ![t[@"target"] isKindOfClass:[NSString class]]) {
                return [CmdResult fail:[NSString stringWithFormat:@"parallel task %lu 'target' must be a string.", (unsigned long)i] code:1];
            }
            for (NSString *numKey in @[@"max", @"maxText", @"maxRefs"]) {
                id nv = t[numKey];
                if (nv != nil) {
                    if (!isStrictJsonNumber(nv)) {
                        return [CmdResult fail:[NSString stringWithFormat:@"parallel task %lu '%@' must be a number.", (unsigned long)i, numKey] code:1];
                    }
                    NSInteger v = [(NSNumber *)nv integerValue];
                    NSInteger lower = [numKey isEqualToString:@"maxRefs"] ? 1 : 0;
                    NSInteger upper = [numKey isEqualToString:@"maxRefs"] ? 5000 : 1000000;
                    if (v < lower || v > upper) {
                        return [CmdResult fail:[NSString stringWithFormat:@"parallel task %lu '%@' must be between %ld and %ld.", (unsigned long)i, numKey, (long)lower, (long)upper] code:1];
                    }
                }
            }
            NSString *op = [t[@"op"] isKindOfClass:[NSString class]] ? t[@"op"] : @"";
            if (![validOps containsObject:op]) {
                return [CmdResult fail:[NSString stringWithFormat:@"parallel task %lu has unsupported op \"%@\".", (unsigned long)i, op] code:1];
            }
            if ([op isEqualToString:@"eval"] && ![t[@"js"] isKindOfClass:[NSString class]]) {
                return [CmdResult fail:[NSString stringWithFormat:@"parallel task %lu (eval) requires string 'js'.", (unsigned long)i] code:1];
            }
            if ([op isEqualToString:@"click"]) {
                id q = t[@"ref"] ?: t[@"query"] ?: t[@"text"] ?: t[@"selector"];
                if (![q isKindOfClass:[NSString class]] || [(NSString *)q length] == 0) {
                    return [CmdResult fail:[NSString stringWithFormat:@"parallel task %lu (click) requires 'ref', 'query', 'text', or 'selector'.", (unsigned long)i] code:1];
                }
            }
            if ([op isEqualToString:@"fill"]) {
                if (![t[@"values"] isKindOfClass:[NSDictionary class]]) {
                    return [CmdResult fail:[NSString stringWithFormat:@"parallel task %lu (fill) requires object 'values'.", (unsigned long)i] code:1];
                }
                if (t[@"click"] != nil && ![t[@"click"] isKindOfClass:[NSString class]]) {
                    return [CmdResult fail:[NSString stringWithFormat:@"parallel task %lu (fill) 'click' must be a string.", (unsigned long)i] code:1];
                }
                if (t[@"files"] != nil) {
                    return [CmdResult fail:[NSString stringWithFormat:@"parallel task %lu (fill) 'files' upload is not supported in parallel; use single-tab fill/upload.", (unsigned long)i] code:1];
                }
                if (t[@"checks"] != nil) {
                    if (![t[@"checks"] isKindOfClass:[NSArray class]]) {
                        return [CmdResult fail:[NSString stringWithFormat:@"parallel task %lu (fill) 'checks' must be an array of non-empty strings.", (unsigned long)i] code:1];
                    }
                    for (id ck in (NSArray *)t[@"checks"]) {
                        if (![ck isKindOfClass:[NSString class]] || [(NSString *)ck length] == 0) {
                            return [CmdResult fail:[NSString stringWithFormat:@"parallel task %lu (fill) 'checks' entries must be non-empty strings.", (unsigned long)i] code:1];
                        }
                    }
                }
            }
            if ([op isEqualToString:@"batch"]) {
                if (![t[@"steps"] isKindOfClass:[NSArray class]] || [(NSArray *)t[@"steps"] count] == 0) {
                    return [CmdResult fail:[NSString stringWithFormat:@"parallel task %lu (batch) requires non-empty array 'steps'.", (unsigned long)i] code:1];
                }
                NSString *bErr = nil; NSInteger badStep = -1;
                if (!validateBatchSteps((NSArray *)t[@"steps"], &bErr, &badStep)) {
                    return [CmdResult fail:[NSString stringWithFormat:@"parallel task %lu invalid batch step %ld: %@", (unsigned long)i, (long)badStep, bErr ?: @"invalid"] code:1];
                }
                for (NSDictionary *st in (NSArray *)t[@"steps"]) {
                    NSString *sop = st[@"op"] ?: @"";
                    if (st[@"files"] != nil) {
                        return [CmdResult fail:[NSString stringWithFormat:@"parallel task %lu batch step 'files' upload is not supported in parallel; use single-tab batch/upload.", (unsigned long)i] code:1];
                    }
                    if (!([sop isEqualToString:@"read"] || [sop isEqualToString:@"snapshot"] || [sop isEqualToString:@"press"] ||
                          [sop isEqualToString:@"scroll"] || (([sop isEqualToString:@"click"] || [sop isEqualToString:@"fill"]) && st[@"verify"] == nil))) {
                        return [CmdResult fail:[NSString stringWithFormat:@"parallel task %lu batch step op \"%@\" is not supported in pipelined parallel batch.", (unsigned long)i, sop] code:1];
                    }
                }
            }
            NSString *tgt = [t[@"target"] isKindOfClass:[NSString class]] ? t[@"target"] : @"active";
            TabTarget tt;
            if (!parseFixedTarget(tgt, &tt)) {
                if (isInvalidFixedTarget(&tt)) return [CmdResult fail:[NSString stringWithFormat:@"parallel task %lu: %@", (unsigned long)i, invalidFixedTargetError(tgt)] code:1];
                needTitles = YES;
            }
        }

        // G3: Start overall deadline BEFORE initial aeListTabs so --timeout covers tab resolution too.
        double tWall0 = nowMono();
        double deadline = tWall0 + timeoutSec;
        NSArray *urls = nil, *names = nil;
        int activeIdx = -1;
        NSString *lErr = nil;
        double listRem = deadline - nowMono();
        if (listRem <= 0) return [CmdResult fail:@"PARALLEL_TIMEOUT" code:2];
        if (!aeListTabsTimeout(&urls, needTitles ? &names : NULL, &activeIdx, MIN(10.0, listRem), &lErr)) {
            return [CmdResult fail:lErr ?: @"Failed to list Safari tabs" code:2];
        }
        if (nowMono() >= deadline) return [CmdResult fail:@"PARALLEL_TIMEOUT" code:2];
        updateKnownTabsFromArrays(urls, names, activeIdx);

        NSMutableArray<NSMutableArray<NSString *> *> *baseUrls = [NSMutableArray arrayWithCapacity:urls.count];
        for (NSArray *wu in urls) [baseUrls addObject:[wu mutableCopy]];

        NSMutableArray<NSMutableDictionary *> *resolved = [NSMutableArray arrayWithCapacity:tasks.count];
        for (NSUInteger i = 0; i < tasks.count; i++) {
            NSDictionary *t = tasks[i];
            NSString *tgt = [t[@"target"] isKindOfClass:[NSString class]] ? t[@"target"] : @"active";
            TabTarget tt;
            int rw = 1, rt = 1;
            NSString *rUrl = @"";
            NSString *verifyExpr = @"";
            NSString *needleSaved = @"";
            NSString *matchTypeSaved = @"";
            if (parseFixedTarget(tgt, &tt)) {
                rw = tt.win;
                if (tt.tab > 0) {
                    rt = tt.tab;
                } else {
                    if (activeIdx <= 0) {
                        return [CmdResult fail:[NSString stringWithFormat:@"parallel task %lu: could not resolve the active Safari tab.", (unsigned long)i] code:2];
                    }
                    rt = activeIdx;
                }
                if (rw < 1 || (NSUInteger)rw > urls.count) {
                    return [CmdResult fail:[NSString stringWithFormat:@"parallel task %lu: window %d not found.", (unsigned long)i, rw] code:2];
                }
                NSArray *wu = urls[(NSUInteger)(rw - 1)];
                if (rt < 1 || (NSUInteger)rt > wu.count) {
                    return [CmdResult fail:[NSString stringWithFormat:@"parallel task %lu: tab %d:%d not found.", (unsigned long)i, rw, rt] code:2];
                }
                rUrl = wu[(NSUInteger)(rt - 1)] ?: @"";
            } else {
                // C5: Match URLs first, falling back to titles only if zero URLs match (consistent with chrome-ctl & safari-ctl).
                NSString *needle = tgt.lowercaseString;
                int urlHits = 0, titleHits = 0;
                int urw = 1, urt = 1, trw = 1, trt = 1;
                NSString *urUrl = @"", *trUrl = @"";
                for (NSUInteger wi = 0; wi < urls.count; wi++) {
                    NSArray *wu = urls[wi];
                    NSArray *wn = (names && wi < names.count) ? names[wi] : nil;
                    for (NSUInteger ti = 0; ti < wu.count; ti++) {
                        NSString *u = wu[ti] ?: @"";
                        NSString *nm = (wn && ti < wn.count) ? (wn[ti] ?: @"") : @"";
                        if ([u.lowercaseString containsString:needle]) {
                            urlHits++; urw = (int)wi + 1; urt = (int)ti + 1; urUrl = u;
                        } else if ([nm.lowercaseString containsString:needle]) {
                            titleHits++; trw = (int)wi + 1; trt = (int)ti + 1; trUrl = u;
                        }
                    }
                }
                int hits = urlHits > 0 ? urlHits : titleHits;
                if (hits == 0) return [CmdResult fail:[NSString stringWithFormat:@"parallel task %lu: no Safari tab matching \"%@\".", (unsigned long)i, tgt] code:2];
                if (hits > 1) return [CmdResult fail:[NSString stringWithFormat:@"parallel task %lu: multiple Safari tabs (%d) match \"%@\".", (unsigned long)i, hits, tgt] code:2];
                NSString *mType = urlHits > 0 ? @"url" : @"title";
                rw = urlHits > 0 ? urw : trw;
                rt = urlHits > 0 ? urt : trt;
                rUrl = urlHits > 0 ? urUrl : trUrl;
                needleSaved = needle;
                matchTypeSaved = mType;
            }
            // G1/C1: Reject ANY target (fixed OR search/title) with empty pURL so every task has exact URL verification from wave 0 onwards.
            if (rUrl.length == 0) {
                return [CmdResult fail:[NSString stringWithFormat:@"parallel task %lu: tab %d:%d has no verifiable URL (empty/Start Page).", (unsigned long)i, rw, rt] code:2];
            }
            verifyExpr = needleSaved.length > 0
                ? buildTabVerifyExpr(needleSaved, matchTypeSaved, rUrl, YES)
                : buildUrlEqualsExpr(rUrl);
            [resolved addObject:[@{@"window": @(rw), @"tab": @(rt), @"url": rUrl, @"verifyExpr": verifyExpr, @"needle": needleSaved, @"matchType": matchTypeSaved} mutableCopy]];
        }

        // Partition tasks into sequential waves so no two tasks in the same wave touch the same (window, tab).
        NSMutableArray<NSMutableArray<NSNumber *> *> *waves = [NSMutableArray array];
        for (NSUInteger i = 0; i < tasks.count; i++) {
            NSString *tk = [NSString stringWithFormat:@"%@:%@", resolved[i][@"window"], resolved[i][@"tab"]];
            BOOL placed = NO;
            for (NSMutableArray<NSNumber *> *wave in waves) {
                BOOL conflict = NO;
                for (NSNumber *existing in wave) {
                    NSUInteger ei = existing.unsignedIntegerValue;
                    NSString *ek = [NSString stringWithFormat:@"%@:%@", resolved[ei][@"window"], resolved[ei][@"tab"]];
                    if ([ek isEqualToString:tk]) { conflict = YES; break; }
                }
                if (!conflict) { [wave addObject:@(i)]; placed = YES; break; }
            }
            if (!placed) [waves addObject:[NSMutableArray arrayWithObject:@(i)]];
        }

        NSMutableDictionary<NSNumber *, NSDictionary *> *resultsMap = [NSMutableDictionary dictionaryWithCapacity:tasks.count];
        NSString *ready = runtimeReadyExpr();
        NSString *bootPfx = runtimeBootPrefix();

        NSString *(^buildSnapExprForTask)(NSDictionary *) = ^NSString *(NSDictionary *t) {
            return buildSnapCallJSFromDict(t, [t[@"op"] isEqualToString:@"snapshot"]);
        };

        NSMutableSet<NSString *> *shiftedTabs = [NSMutableSet set];
        for (NSUInteger wIdx = 0; wIdx < waves.count; wIdx++) {
            NSMutableArray<NSNumber *> *activeWave = [NSMutableArray arrayWithCapacity:waves[wIdx].count];
            for (NSNumber *idxN in waves[wIdx]) {
                NSUInteger idx = idxN.unsignedIntegerValue;
                NSString *tk = [NSString stringWithFormat:@"%@:%@", resolved[idx][@"window"], resolved[idx][@"tab"]];
                if ([shiftedTabs containsObject:tk]) {
                    resultsMap[idxN] = @{@"ok": @NO, @"index": idxN, @"op": tasks[idx][@"op"] ?: @"",
                        @"window": resolved[idx][@"window"], @"tab": resolved[idx][@"tab"],
                        @"error": @"TAB_SHIFTED: target tab shifted in an earlier wave", @"ms": @0};
                } else {
                    [activeWave addObject:idxN];
                }
            }
            if (activeWave.count == 0) continue;
            NSArray<NSNumber *> *wave = activeWave;
            double rem = deadline - nowMono();
            if (rem <= 0) {
                for (NSNumber *idxN in wave) {
                    NSUInteger idx = idxN.unsignedIntegerValue;
                    resultsMap[idxN] = @{@"ok": @NO, @"index": idxN, @"op": tasks[idx][@"op"] ?: @"",
                        @"window": resolved[idx][@"window"], @"tab": resolved[idx][@"tab"], @"error": @"PARALLEL_TIMEOUT", @"ms": @0};
                }
                continue;
            }
            double tWave0 = nowMono();
            NSMutableArray<NSString *> *waveCalls = [NSMutableArray arrayWithCapacity:wave.count];
            NSMutableArray<NSNumber *> *waveNeedsRt = [NSMutableArray arrayWithCapacity:wave.count];
            NSMutableArray<NSNumber *> *waveWantSnap = [NSMutableArray arrayWithCapacity:wave.count];
            NSMutableArray<NSNumber *> *waveOpMutates = [NSMutableArray arrayWithCapacity:wave.count];
            NSMutableArray<NSNumber *> *waveNeedsSettle = [NSMutableArray arrayWithCapacity:wave.count];
            NSString *needFullTok = uniqueSentinel(@"NEED_FULL");
            NSString *needInitTok = uniqueSentinel(@"NEED_INIT");
            NSString *tabShiftTok = uniqueSentinel(@"TAB_SHIFT");

            for (NSUInteger k = 0; k < wave.count; k++) {
                NSUInteger idx = wave[k].unsignedIntegerValue;
                NSDictionary *t = tasks[idx];
                NSString *op = t[@"op"] ?: @"";
                BOOL stepAllow = allowSubmit && isStrictJsonTrue(t[@"allowSubmit"]);
                BOOL wantSnap = isStrictJsonTrue(t[@"snapshot"]) && ([op isEqualToString:@"click"] || [op isEqualToString:@"fill"] || [op isEqualToString:@"batch"]);
                BOOL opMutates = [op isEqualToString:@"click"] || [op isEqualToString:@"fill"] || [op isEqualToString:@"eval"];
                if ([op isEqualToString:@"batch"]) {
                    for (NSDictionary *bst in (NSArray *)t[@"steps"]) {
                        if (!batchStepIsReadOnly(bst)) { opMutates = YES; break; }
                    }
                }
                BOOL doSettle = wantSnap && opMutates;
                [waveWantSnap addObject:@(wantSnap)];
                [waveOpMutates addObject:@(opMutates)];
                [waveNeedsSettle addObject:@(doSettle)];

                if ([op isEqualToString:@"eval"]) {
                    [waveCalls addObject:(NSString *)t[@"js"]];
                    [waveNeedsRt addObject:@NO];
                } else if ([op isEqualToString:@"read"]) {
                    NSInteger maxC = parallelReadMaxChars(t);
                    if (!readDictNeedsRuntime(t)) {
                        [waveCalls addObject:buildFastInlineReadJS(maxC, needFullTok)];
                        [waveNeedsRt addObject:@NO];
                    } else {
                        [waveCalls addObject:buildReadCallJSFromDict(t, maxC)];
                        [waveNeedsRt addObject:@YES];
                    }
                } else if ([op isEqualToString:@"snapshot"]) {
                    [waveCalls addObject:buildSnapExprForTask(t)];
                    [waveNeedsRt addObject:@YES];
                } else if ([op isEqualToString:@"click"]) {
                    NSString *q = t[@"ref"] ?: t[@"query"] ?: t[@"text"] ?: t[@"selector"] ?: @"";
                    BOOL isCss = (isStrictJsonTrue(t[@"css"]) || (t[@"selector"] != nil && t[@"ref"] == nil)) && ![q hasPrefix:@"@e"];
                    NSString *base = [NSString stringWithFormat:@"window.__sctl.click(%@, %@, %@, \"\", false, %@)",
                        jsonStringLiteral(q), isCss ? @"true" : @"false", stepAllow ? @"true" : @"false",
                        jsonEncode(@{@"literalText": @(isStrictJsonTrue(t[@"literalText"]) || isStrictJsonTrue(t[@"literal"])), @"strict": @(isStrictJsonTrue(t[@"strict"])), @"heal": @(isStrictJsonTrue(t[@"heal"])), @"doubleClick": @(isStrictJsonTrue(t[@"double"]) || isStrictJsonTrue(t[@"doubleClick"]))}, NO)];
                    [waveCalls addObject:wantSnap ? [NSString stringWithFormat:@"(()=>{%@return %@;})()", settleArmJS(), base] : base];
                    [waveNeedsRt addObject:@YES];
                } else if ([op isEqualToString:@"fill"]) {
                    NSString *fillExpr = [NSString stringWithFormat:@"window.__sctl.fill(%@, {}, %@, %@)",
                        jsonEncode(t[@"values"] ?: @{}, NO), jsonEncode([t[@"checks"] isKindOfClass:[NSArray class]] ? t[@"checks"] : @[], NO), stepAllow ? @"true" : @"false"];
                    NSString *clickQ = [t[@"click"] isKindOfClass:[NSString class]] ? t[@"click"] : @"";
                    NSString *base = fillExpr;
                    if (clickQ.length > 0) {
                        BOOL isCss = isStrictJsonTrue(t[@"css"]) && ![clickQ hasPrefix:@"@e"];
                        NSString *clkExpr = [NSString stringWithFormat:@"window.__sctl.click(%@, %@, %@, \"\", false, {})",
                            jsonStringLiteral(clickQ), isCss ? @"true" : @"false", stepAllow ? @"true" : @"false"];
                        base = [NSString stringWithFormat:@"(()=>{%@const ss=window.__sctl.safeStringify||JSON.stringify;const f=JSON.parse(%@);if(!f.ok)return ss(f);const uv=Object.values(f.filled||{}).some(x=>x&&x.verified===false)||Object.values(f.checked||{}).some(x=>x&&x.verified===false);if(uv){f.ok=false;f.error='UNVERIFIED_ASYNC_CHECK';return ss(f);}const c=JSON.parse(%@);f.click=c;if(!c.ok){f.ok=false;if(c.blocked)f.blocked=true;if(c.reason)f.reason=c.reason;}return ss(f);})()",
                            wantSnap ? settleArmJS() : @"", fillExpr, clkExpr];
                    } else if (wantSnap) {
                        base = [NSString stringWithFormat:@"(()=>{%@return %@;})()", settleArmJS(), fillExpr];
                    }
                    [waveCalls addObject:base];
                    [waveNeedsRt addObject:@YES];
                } else {
                    NSMutableArray *chunk = [NSMutableArray array];
                    NSArray *stArr = (NSArray *)t[@"steps"];
                    for (NSUInteger sj = 0; sj < stArr.count; sj++) {
                        NSMutableDictionary *st = [stArr[sj] mutableCopy];
                        st[@"_stepIdx"] = @(sj);
                        [chunk addObject:st];
                    }
                    NSString *base = [NSString stringWithFormat:@"window.__sctl.runDomBatch(%@, %@)",
                        jsonEncode(chunk, NO), stepAllow ? @"true" : @"false"];
                    [waveCalls addObject:doSettle ? [NSString stringWithFormat:@"(()=>{%@return %@;})()", settleArmJS(), base] : base];
                    [waveNeedsRt addObject:@YES];
                }
            }

            NSMutableDictionary<NSNumber *, NSString *> *raws = [NSMutableDictionary dictionary];
            NSMutableDictionary<NSNumber *, NSString *> *errs = [NSMutableDictionary dictionary];
            aePipeline(wave.count, MIN(30.0, rem), ^OSStatus(NSUInteger k, pid_t pid, AppleEvent *evt) {
                NSUInteger idx = wave[k].unsignedIntegerValue;
                int rw = [resolved[idx][@"window"] intValue], rt = [resolved[idx][@"tab"] intValue];
                NSString *vExpr = resolved[idx][@"verifyExpr"] ?: @"";
                NSString *call = waveCalls[k];
                NSString *js = call;
                if ([waveNeedsRt[k] boolValue]) {
                    js = isRuntimeLikelyLoaded(rw, rt, resolved[idx][@"url"] ?: @"")
                        ? [NSString stringWithFormat:@"(%@)?(%@):%@", ready, call, jsonStringLiteral(needInitTok)]
                        : [NSString stringWithFormat:@"if(!(%@)){%@;}\n%@", ready, bootPfx, call];
                }
                if (vExpr.length > 0) {
                    js = wrapVerifiedRawJS(vExpr, tabShiftTok, js);
                }
                return buildTabJSEvent(pid, rw, rt, js, evt);
            }, ^(NSUInteger k, const AppleEvent *reply, OSStatus err) {
                NSString *e = aeExtractReplyError(reply, err);
                if (e) errs[@(k)] = e; else raws[@(k)] = parseTextReply(reply);
            });

            // Retry any cold tabs needing runtime boot in one pipelined second burst (never re-running plain eval!).
            NSMutableArray<NSNumber *> *needRetry = [NSMutableArray array];
            for (NSUInteger k = 0; k < wave.count; k++) {
                NSString *rv = raws[@(k)];
                NSUInteger idx = wave[k].unsignedIntegerValue;
                BOOL isRead = [tasks[idx][@"op"] isEqualToString:@"read"];
                if (([waveNeedsRt[k] boolValue] && [rv isEqualToString:needInitTok]) || (isRead && [rv isEqualToString:needFullTok])) {
                    [needRetry addObject:@(k)];
                } else if ([waveNeedsRt[k] boolValue] && !errs[@(k)] && rv.length > 0 && ![rv isEqualToString:tabShiftTok]) {
                    markRuntimeLoaded([resolved[idx][@"window"] intValue], [resolved[idx][@"tab"] intValue], resolved[idx][@"url"] ?: @"");
                }
            }
            if (needRetry.count > 0 && deadline - nowMono() > 0) {
                aePipeline(needRetry.count, MIN(30.0, deadline - nowMono()), ^OSStatus(NSUInteger rj, pid_t pid, AppleEvent *evt) {
                    NSUInteger k = needRetry[rj].unsignedIntegerValue;
                    NSUInteger idx = wave[k].unsignedIntegerValue;
                    NSDictionary *t = tasks[idx];
                    NSString *vExpr = resolved[idx][@"verifyExpr"] ?: @"";
                    NSString *call = waveCalls[k];
                    if ([raws[@(k)] isEqualToString:needFullTok]) {
                        NSInteger maxC = parallelReadMaxChars(t);
                        call = [NSString stringWithFormat:@"window.__sctl.read(%@)",
                            jsonEncode(@{@"max": @(maxC), @"links": @NO, @"forms": @NO, @"buttons": @NO}, NO)];
                    }
                    NSString *js = [NSString stringWithFormat:@"if(!(%@)){%@;}\n%@", ready, bootPfx, call];
                    if (vExpr.length > 0) {
                        js = wrapVerifiedRawJS(vExpr, tabShiftTok, js);
                    }
                    return buildTabJSEvent(pid, [resolved[idx][@"window"] intValue], [resolved[idx][@"tab"] intValue], js, evt);
                }, ^(NSUInteger rj, const AppleEvent *reply, OSStatus err) {
                    NSUInteger k = needRetry[rj].unsignedIntegerValue;
                    NSUInteger idx = wave[k].unsignedIntegerValue;
                    NSString *e = aeExtractReplyError(reply, err);
                    if (e) errs[@(k)] = e; else {
                        NSString *rv = parseTextReply(reply);
                        raws[@(k)] = rv;
                        if (![rv isEqualToString:tabShiftTok]) {
                            markRuntimeLoaded([resolved[idx][@"window"] intValue], [resolved[idx][@"tab"] intValue], resolved[idx][@"url"] ?: @"");
                        }
                    }
                });
            }

            // Parse wave results and identify any tabs needing pipelined adaptive settle + trailing snapshot.
            NSMutableArray<NSMutableDictionary *> *waveObjs = [NSMutableArray arrayWithCapacity:wave.count];
            NSMutableArray<NSNumber *> *snapKs = [NSMutableArray array];
            for (NSUInteger k = 0; k < wave.count; k++) {
                NSUInteger idx = wave[k].unsignedIntegerValue;
                NSDictionary *t = tasks[idx];
                NSString *op = t[@"op"] ?: @"";
                int rw = [resolved[idx][@"window"] intValue], rt = [resolved[idx][@"tab"] intValue];
                NSMutableDictionary *obj = nil;
                if (errs[@(k)]) {
                    obj = [@{@"ok": @NO, @"error": errs[@(k)]} mutableCopy];
                } else if ([raws[@(k)] isEqualToString:tabShiftTok]) {
                    obj = [@{@"ok": @NO, @"error": @"TAB_SHIFTED: target tab changed before execution"} mutableCopy];
                    [shiftedTabs addObject:[NSString stringWithFormat:@"%d:%d", rw, rt]];
                } else if ([op isEqualToString:@"eval"]) {
                    obj = [@{@"ok": @YES, @"value": raws[@(k)] ?: @""} mutableCopy];
                } else {
                    id po = raws[@(k)] ? jsonParse(raws[@(k)]) : nil;
                    if ([po isKindOfClass:[NSDictionary class]]) {
                        obj = [po mutableCopy];
                        if (obj[@"ok"] == nil) obj[@"ok"] = @YES;
                    } else {
                        obj = [@{@"ok": @NO, @"error": @"Invalid JSON from page runtime"} mutableCopy];
                    }
                }
                obj[@"index"] = @(idx);
                obj[@"op"] = op;
                obj[@"window"] = @(rw);
                obj[@"tab"] = @(rt);
                if ([waveWantSnap[k] boolValue] && [obj[@"ok"] boolValue]) [snapKs addObject:@(k)];
                [waveObjs addObject:obj];
            }

            // Helper for C5/C7/C10/G2/G4/G11: verify current task AND all later-wave search predicates on the same (rw, rt) against baseUrls.
            BOOL (^tabNeedsTitlesForWaveAndLater)(NSUInteger) = ^BOOL(NSUInteger idx) {
                if ([resolved[idx][@"matchType"] isEqualToString:@"title"]) return YES;
                int rw = [resolved[idx][@"window"] intValue], rt = [resolved[idx][@"tab"] intValue];
                for (NSUInteger lw = wIdx + 1; lw < waves.count; lw++) {
                    for (NSNumber *lIdxN in waves[lw]) {
                        NSUInteger lIdx = lIdxN.unsignedIntegerValue;
                        if ([resolved[lIdx][@"window"] intValue] == rw && [resolved[lIdx][@"tab"] intValue] == rt &&
                            [resolved[lIdx][@"matchType"] isEqualToString:@"title"]) return YES;
                    }
                }
                return NO;
            };
            BOOL (^tabShiftedInSnapshot)(NSUInteger, NSArray *, NSArray *, NSString **) = ^BOOL(NSUInteger idx, NSArray *cUrls, NSArray *cNames, NSString **outNewUrl) {
                int rw = [resolved[idx][@"window"] intValue], rt = [resolved[idx][@"tab"] intValue];
                NSString *lastUrl = resolved[idx][@"url"] ?: @"";
                NSString *ndl = resolved[idx][@"needle"] ?: @"";
                NSString *mType = resolved[idx][@"matchType"] ?: @"url";
                if (tabSnapshotShowsShift(rw, rt, lastUrl, ndl, mType, baseUrls, cUrls, cNames, outNewUrl)) return YES;
                for (NSUInteger lw = wIdx + 1; lw < waves.count; lw++) {
                    for (NSNumber *lIdxN in waves[lw]) {
                        NSUInteger lIdx = lIdxN.unsignedIntegerValue;
                        if ([resolved[lIdx][@"window"] intValue] == rw && [resolved[lIdx][@"tab"] intValue] == rt) {
                            NSString *lUrl = resolved[lIdx][@"url"] ?: @"";
                            NSString *lNdl = resolved[lIdx][@"needle"] ?: @"";
                            NSString *lMType = resolved[lIdx][@"matchType"] ?: @"url";
                            if (tabSnapshotShowsShift(rw, rt, lUrl, lNdl, lMType, baseUrls, cUrls, cNames, NULL)) return YES;
                        }
                    }
                }
                return NO;
            };

            // Pipeline adaptive settle + trailing snapshots concurrently across all snapKs in this wave.
            NSMutableDictionary<NSString *, NSString *> *verifiedNavUrlByTab = [NSMutableDictionary dictionary];
            if (snapKs.count > 0) {
                NSMutableSet<NSNumber *> *unsettled = [NSMutableSet set];
                NSMutableDictionary<NSNumber *, NSNumber *> *settleMsByK = [NSMutableDictionary dictionary];
                for (NSNumber *kN in snapKs) {
                    if ([waveNeedsSettle[kN.unsignedIntegerValue] boolValue]) [unsettled addObject:kN];
                    else settleMsByK[kN] = @0;
                }
                NSMutableSet<NSNumber *> *shiftedSnapKs = [NSMutableSet set];
                NSMutableSet<NSNumber *> *timedOutSnapKs = [NSMutableSet set];
                NSMutableDictionary<NSNumber *, NSString *> *navVerifyExprByK = [NSMutableDictionary dictionary];
                double tSettle0 = nowMono();
                double settleDl = MIN(deadline, tSettle0 + SETTLE_MAX_SEC);
                NSString *sExpr = [NSString stringWithFormat:@"(%@)?'true':'false'", settleExprJS()];
                NSString *(^baseVerifyForTask)(NSUInteger, NSNumber *) = ^NSString *(NSUInteger idx, NSNumber *kN) {
                    NSString *vE = navVerifyExprByK[kN];
                    if (vE.length > 0) return vE;
                    // G2: Always verify the exact resolved URL for ALL target types (active, W:T, AND search) so
                    // inserting a sibling tab matching the same substring (e.g. /orders/2 before /orders/1) triggers tabSnapshotShowsShift.
                    NSString *rU = resolved[idx][@"url"] ?: @"";
                    if (rU.length > 0) return buildUrlEqualsExpr(rU);
                    NSString *ndl = resolved[idx][@"needle"] ?: @"";
                    NSString *mType = resolved[idx][@"matchType"] ?: @"url";
                    return ndl.length > 0 ? buildTabVerifyExpr(ndl, mType, nil, NO) : @"";
                };
                while (unsettled.count > 0 && nowMono() < settleDl) {
                    double pollRem = settleDl - nowMono();
                    if (pollRem <= 0) break;
                    NSArray<NSNumber *> *batchUn = unsettled.allObjects;
                    NSMutableDictionary<NSNumber *, NSString *> *sRaws = [NSMutableDictionary dictionary];
                    aePipeline(batchUn.count, MIN(5.0, pollRem), ^OSStatus(NSUInteger si, pid_t pid, AppleEvent *evt) {
                        NSUInteger k = batchUn[si].unsignedIntegerValue;
                        NSUInteger idx = wave[k].unsignedIntegerValue;
                        NSString *vE = baseVerifyForTask(idx, batchUn[si]);
                        NSString *js = vE.length > 0 ? wrapVerifiedRawJS(vE, tabShiftTok, sExpr) : sExpr;
                        return buildTabJSEvent(pid, [resolved[idx][@"window"] intValue], [resolved[idx][@"tab"] intValue], js, evt);
                    }, ^(NSUInteger si, const AppleEvent *reply, OSStatus err) {
                        if (!aeExtractReplyError(reply, err)) sRaws[@(si)] = parseTextReply(reply);
                    });
                    NSMutableArray<NSNumber *> *mismatched = [NSMutableArray array];
                    for (NSUInteger si = 0; si < batchUn.count; si++) {
                        NSString *sr = sRaws[@(si)];
                        if ([sr isEqualToString:@"true"]) {
                            [unsettled removeObject:batchUn[si]];
                            settleMsByK[batchUn[si]] = @((long long)((nowMono() - tSettle0) * 1000.0));
                        } else if ([sr isEqualToString:tabShiftTok]) {
                            [mismatched addObject:batchUn[si]];
                        }
                    }
                    if (mismatched.count > 0) {
                        // G11: Single shared tab-list refresh for all mismatches in this poll turn.
                        double remChk = deadline - nowMono();
                        if (remChk <= 0) {
                            long long elMs = (long long)((nowMono() - tSettle0) * 1000.0);
                            for (NSNumber *kN in mismatched) { [unsettled removeObject:kN]; settleMsByK[kN] = @(elMs); [timedOutSnapKs addObject:kN]; }
                        } else {
                            BOOL wantN = NO;
                            for (NSNumber *kN in mismatched) {
                                NSUInteger idx = wave[kN.unsignedIntegerValue].unsignedIntegerValue;
                                if (tabNeedsTitlesForWaveAndLater(idx)) { wantN = YES; break; }
                            }
                            NSArray *cUrls = nil, *cNames = nil; int cAct = -1; NSString *cErr = nil;
                            BOOL listed = aeListTabsTimeout(&cUrls, wantN ? &cNames : NULL, &cAct, MIN(5.0, remChk), &cErr);
                            NSMutableArray<NSArray *> *pendingBaseUpdates = [NSMutableArray array];
                            long long elMs = (long long)((nowMono() - tSettle0) * 1000.0);
                            for (NSNumber *kN in mismatched) {
                                NSUInteger idx = wave[kN.unsignedIntegerValue].unsignedIntegerValue;
                                NSString *newUrl = nil;
                                if (!listed) {
                                    [unsettled removeObject:kN];
                                    settleMsByK[kN] = @(elMs);
                                    if (nowMono() >= deadline) [timedOutSnapKs addObject:kN];
                                    else [shiftedSnapKs addObject:kN];
                                } else if (tabShiftedInSnapshot(idx, cUrls, cNames, &newUrl)) {
                                    [unsettled removeObject:kN];
                                    settleMsByK[kN] = @(elMs);
                                    [shiftedSnapKs addObject:kN];
                                } else if (newUrl.length > 0) {
                                    // G4/C4/C7/G2/G3/C14: Classify all mismatches against the same baseUrls snapshot, then update baseUrls after loop.
                                    navVerifyExprByK[kN] = buildUrlEqualsExpr(newUrl);
                                    int rw = [resolved[idx][@"window"] intValue], rt = [resolved[idx][@"tab"] intValue];
                                    resolved[idx][@"url"] = newUrl;
                                    [pendingBaseUpdates addObject:@[@(rw), @(rt), newUrl]];
                                    NSString *tk = [NSString stringWithFormat:@"%d:%d", rw, rt];
                                    verifiedNavUrlByTab[tk] = newUrl;
                                }
                            }
                            for (NSArray *upd in pendingBaseUpdates) {
                                int rw = [upd[0] intValue], rt = [upd[1] intValue];
                                if (rw >= 1 && (NSUInteger)rw <= baseUrls.count && rt >= 1 && (NSUInteger)rt <= baseUrls[(NSUInteger)(rw - 1)].count) {
                                    baseUrls[(NSUInteger)(rw - 1)][(NSUInteger)(rt - 1)] = upd[2];
                                }
                            }
                        }
                    }
                    if (unsettled.count > 0 && nowMono() < settleDl) usleep(8000);
                }
                long long finalSettleMs = (long long)((nowMono() - tSettle0) * 1000.0);
                NSMutableArray<NSNumber *> *liveSnapKs = [NSMutableArray arrayWithCapacity:snapKs.count];
                for (NSNumber *kN in snapKs) {
                    NSUInteger k = kN.unsignedIntegerValue;
                    if ([timedOutSnapKs containsObject:kN]) {
                        waveObjs[k][@"ok"] = @NO;
                        waveObjs[k][@"settled"] = @NO;
                        waveObjs[k][@"settleMs"] = settleMsByK[kN] ?: @(finalSettleMs);
                        waveObjs[k][@"snapshot"] = [NSNull null];
                        waveObjs[k][@"error"] = @"PARALLEL_TIMEOUT: timed out during settle";
                    } else if ([shiftedSnapKs containsObject:kN]) {
                        NSUInteger idx = wave[k].unsignedIntegerValue;
                        [shiftedTabs addObject:[NSString stringWithFormat:@"%@:%@", resolved[idx][@"window"], resolved[idx][@"tab"]]];
                        waveObjs[k][@"ok"] = @NO;
                        waveObjs[k][@"settled"] = @NO;
                        waveObjs[k][@"settleMs"] = settleMsByK[kN] ?: @(finalSettleMs);
                        waveObjs[k][@"snapshot"] = [NSNull null];
                        waveObjs[k][@"error"] = @"TAB_SHIFTED: target tab changed during settle (action may have executed)";
                    } else {
                        waveObjs[k][@"settled"] = (![unsettled containsObject:kN]) ? @YES : @NO;
                        waveObjs[k][@"settleMs"] = settleMsByK[kN] ?: @(finalSettleMs);
                        [liveSnapKs addObject:kN];
                    }
                }
                if (liveSnapKs.count > 0 && deadline - nowMono() > 0) {
                    NSMutableDictionary<NSNumber *, NSString *> *snRaws = [NSMutableDictionary dictionary];
                    NSMutableDictionary<NSNumber *, NSString *> *snErrs = [NSMutableDictionary dictionary];
                    aePipeline(liveSnapKs.count, MIN(15.0, deadline - nowMono()), ^OSStatus(NSUInteger si, pid_t pid, AppleEvent *evt) {
                        NSUInteger k = liveSnapKs[si].unsignedIntegerValue;
                        NSUInteger idx = wave[k].unsignedIntegerValue;
                        NSString *sc = buildSnapExprForTask(tasks[idx]);
                        NSString *js = [NSString stringWithFormat:@"if(!(%@)){%@;}\n%@", ready, bootPfx, sc];
                        NSString *vE = baseVerifyForTask(idx, liveSnapKs[si]);
                        if (vE.length > 0) js = wrapVerifiedRawJS(vE, tabShiftTok, js);
                        return buildTabJSEvent(pid, [resolved[idx][@"window"] intValue], [resolved[idx][@"tab"] intValue], js, evt);
                    }, ^(NSUInteger si, const AppleEvent *reply, OSStatus err) {
                        NSString *e = aeExtractReplyError(reply, err);
                        if (e) snErrs[@(si)] = e; else snRaws[@(si)] = parseTextReply(reply);
                    });
                    NSMutableArray<NSNumber *> *snapMismatched = [NSMutableArray array];
                    for (NSUInteger si = 0; si < liveSnapKs.count; si++) {
                        NSUInteger k = liveSnapKs[si].unsignedIntegerValue;
                        if ([snRaws[@(si)] isEqualToString:tabShiftTok]) {
                            // G8: Read-only batches cannot cause navigation; fail immediately as TAB_SHIFTED without listing tabs.
                            if (![waveOpMutates[k] boolValue]) {
                                NSUInteger idx = wave[k].unsignedIntegerValue;
                                [shiftedTabs addObject:[NSString stringWithFormat:@"%@:%@", resolved[idx][@"window"], resolved[idx][@"tab"]]];
                                waveObjs[k][@"ok"] = @NO;
                                waveObjs[k][@"snapshot"] = [NSNull null];
                                waveObjs[k][@"error"] = @"TAB_SHIFTED: target tab changed before snapshot";
                            } else {
                                [snapMismatched addObject:liveSnapKs[si]];
                            }
                            continue;
                        }
                        id sp = snRaws[@(si)] ? jsonParse(snRaws[@(si)]) : nil;
                        if ([sp isKindOfClass:[NSDictionary class]]) {
                            waveObjs[k][@"snapshot"] = sp;
                            if (sp[@"ok"] != nil && ![sp[@"ok"] boolValue]) {
                                waveObjs[k][@"ok"] = @NO;
                                waveObjs[k][@"error"] = sp[@"error"] ?: @"Snapshot failed after action";
                            }
                        } else {
                            waveObjs[k][@"ok"] = @NO;
                            waveObjs[k][@"snapshot"] = [NSNull null];
                            waveObjs[k][@"snapshotError"] = snErrs[@(si)] ?: @"Invalid JSON from snapshot";
                            waveObjs[k][@"error"] = snErrs[@(si)] ?: @"Snapshot failed after action";
                        }
                    }
                    if (snapMismatched.count > 0) {
                        double remChk = deadline - nowMono();
                        if (remChk <= 0) {
                            for (NSNumber *kN in snapMismatched) {
                                NSUInteger k = kN.unsignedIntegerValue;
                                waveObjs[k][@"ok"] = @NO;
                                waveObjs[k][@"snapshot"] = [NSNull null];
                                waveObjs[k][@"snapshotError"] = @"PARALLEL_TIMEOUT";
                                waveObjs[k][@"error"] = @"PARALLEL_TIMEOUT: timed out before requested snapshot";
                            }
                        } else {
                            BOOL wantN = NO;
                            for (NSNumber *kN in snapMismatched) {
                                NSUInteger idx = wave[kN.unsignedIntegerValue].unsignedIntegerValue;
                                if (tabNeedsTitlesForWaveAndLater(idx)) { wantN = YES; break; }
                            }
                            NSArray *cUrls = nil, *cNames = nil; int cAct = -1; NSString *cErr = nil;
                            BOOL listed = aeListTabsTimeout(&cUrls, wantN ? &cNames : NULL, &cAct, MIN(5.0, remChk), &cErr);
                            NSMutableArray<NSArray *> *snapNavWork = [NSMutableArray array];
                            for (NSNumber *kN in snapMismatched) {
                                NSUInteger k = kN.unsignedIntegerValue;
                                NSUInteger idx = wave[k].unsignedIntegerValue;
                                NSString *newUrl = nil;
                                if (nowMono() >= deadline) {
                                    waveObjs[k][@"ok"] = @NO;
                                    waveObjs[k][@"snapshot"] = [NSNull null];
                                    waveObjs[k][@"snapshotError"] = @"PARALLEL_TIMEOUT";
                                    waveObjs[k][@"error"] = @"PARALLEL_TIMEOUT: timed out before requested snapshot";
                                } else if (!listed || tabShiftedInSnapshot(idx, cUrls, cNames, &newUrl) || newUrl.length == 0) {
                                    [shiftedTabs addObject:[NSString stringWithFormat:@"%@:%@", resolved[idx][@"window"], resolved[idx][@"tab"]]];
                                    waveObjs[k][@"ok"] = @NO;
                                    waveObjs[k][@"snapshot"] = [NSNull null];
                                    waveObjs[k][@"error"] = @"TAB_SHIFTED: target tab changed before snapshot (action may have executed)";
                                } else {
                                    [snapNavWork addObject:@[kN, newUrl]];
                                }
                            }
                            for (NSArray *nw in snapNavWork) {
                                NSNumber *kN = nw[0];
                                NSString *newUrl = nw[1];
                                NSUInteger k = kN.unsignedIntegerValue;
                                NSUInteger idx = wave[k].unsignedIntegerValue;
                                int rw = [resolved[idx][@"window"] intValue], rt = [resolved[idx][@"tab"] intValue];
                                resolved[idx][@"url"] = newUrl;
                                if (rw >= 1 && (NSUInteger)rw <= baseUrls.count && rt >= 1 && (NSUInteger)rt <= baseUrls[(NSUInteger)(rw - 1)].count) {
                                    baseUrls[(NSUInteger)(rw - 1)][(NSUInteger)(rt - 1)] = newUrl;
                                }
                                NSString *tk = [NSString stringWithFormat:@"%d:%d", rw, rt];
                                verifiedNavUrlByTab[tk] = newUrl;
                            }
                            for (NSArray *nw in snapNavWork) {
                                NSNumber *kN = nw[0];
                                NSString *newUrl = nw[1];
                                NSUInteger k = kN.unsignedIntegerValue;
                                NSUInteger idx = wave[k].unsignedIntegerValue;
                                int rw = [resolved[idx][@"window"] intValue], rt = [resolved[idx][@"tab"] intValue];
                                NSString *newUrlVerify = buildUrlEqualsExpr(newUrl);
                                // G6: snapMismatched contains only mutating tasks (read-only batches failed immediately above).
                                double sRem = MIN(deadline - nowMono(), SETTLE_MAX_SEC);
                                if (sRem > 0) {
                                    NSString *vSettle = [NSString stringWithFormat:@"(%@ && Boolean(%@))", newUrlVerify, settleExprJS()];
                                    NSDictionary *sr2 = waitExprOnTabDeadlineEx(rw, rt, nil, nil, nil, nil, vSettle, nowMono() + sRem, 0.008, nil, nil);
                                    waveObjs[k][@"settled"] = [sr2[@"ok"] boolValue] ? @YES : @NO;
                                    waveObjs[k][@"settleMs"] = @([waveObjs[k][@"settleMs"] longLongValue] + [sr2[@"elapsedMs"] longLongValue]);
                                } else {
                                    waveObjs[k][@"settled"] = @NO;
                                }
                                if (deadline - nowMono() <= 0) {
                                    waveObjs[k][@"ok"] = @NO;
                                    waveObjs[k][@"snapshot"] = [NSNull null];
                                    waveObjs[k][@"snapshotError"] = @"PARALLEL_TIMEOUT";
                                    waveObjs[k][@"error"] = @"PARALLEL_TIMEOUT: timed out before requested snapshot";
                                } else {
                                    NSString *rErr = nil; int rCode = 0; BOOL rShifted = NO;
                                    NSString *raw2 = evalRuntimeOnVerifiedTabEx(rw, rt, newUrlVerify, buildSnapExprForTask(tasks[idx]),
                                        NO, MIN(10.0, deadline - nowMono()), &rErr, &rCode, &rShifted);
                                    id sp2 = raw2 ? jsonParse(raw2) : nil;
                                    if ([sp2 isKindOfClass:[NSDictionary class]]) {
                                        waveObjs[k][@"snapshot"] = sp2;
                                        if (sp2[@"ok"] != nil && ![sp2[@"ok"] boolValue]) {
                                            waveObjs[k][@"ok"] = @NO;
                                            waveObjs[k][@"error"] = sp2[@"error"] ?: @"Snapshot failed after action";
                                        }
                                    } else {
                                        if (rShifted) {
                                            [shiftedTabs addObject:[NSString stringWithFormat:@"%d:%d", rw, rt]];
                                            rErr = @"TAB_SHIFTED: target tab changed before snapshot (action may have executed)";
                                        }
                                        waveObjs[k][@"ok"] = @NO;
                                        waveObjs[k][@"snapshot"] = [NSNull null];
                                        waveObjs[k][@"snapshotError"] = rErr ?: @"Invalid JSON from snapshot";
                                        waveObjs[k][@"error"] = rErr ?: @"Snapshot failed after action";
                                    }
                                }
                            }
                        }
                    }
                } else if (liveSnapKs.count > 0) {
                    for (NSNumber *kN in liveSnapKs) {
                        NSUInteger k = kN.unsignedIntegerValue;
                        waveObjs[k][@"ok"] = @NO;
                        waveObjs[k][@"snapshot"] = [NSNull null];
                        waveObjs[k][@"snapshotError"] = @"PARALLEL_TIMEOUT";
                        waveObjs[k][@"error"] = @"PARALLEL_TIMEOUT: timed out before requested snapshot";
                    }
                }
            }

            long long waveMs = (long long)((nowMono() - tWave0) * 1000.0);
            NSMutableDictionary<NSString *, NSString *> *updatedTabUrls = [NSMutableDictionary dictionary];
            NSMutableDictionary<NSString *, NSString *> *updatedTabTitles = [NSMutableDictionary dictionary];
            NSMutableDictionary<NSString *, NSNumber *> *waveMutIdxByTab = [NSMutableDictionary dictionary];
            for (NSUInteger k = 0; k < wave.count; k++) {
                waveObjs[k][@"ms"] = @(waveMs);
                resultsMap[wave[k]] = waveObjs[k];
                // C12/G1/G6/G8: Only mutating tasks can legitimately navigate a tab; keep original URL/verifyExpr intact for read-only batches.
                if (wIdx + 1 < waves.count && [waveObjs[k][@"ok"] boolValue] && [waveOpMutates[k] boolValue]) {
                    NSUInteger idx = wave[k].unsignedIntegerValue;
                    NSString *tk = [NSString stringWithFormat:@"%@:%@", resolved[idx][@"window"], resolved[idx][@"tab"]];
                    NSString *snapUrl = ([waveObjs[k][@"snapshot"] isKindOfClass:[NSDictionary class]] && [waveObjs[k][@"snapshot"][@"url"] isKindOfClass:[NSString class]])
                        ? waveObjs[k][@"snapshot"][@"url"] : nil;
                    NSString *snapTitle = ([waveObjs[k][@"snapshot"] isKindOfClass:[NSDictionary class]] && [waveObjs[k][@"snapshot"][@"title"] isKindOfClass:[NSString class]])
                        ? waveObjs[k][@"snapshot"][@"title"] : nil;
                    if (snapUrl.length > 0) {
                        updatedTabUrls[tk] = snapUrl;
                        if (snapTitle.length > 0) updatedTabTitles[tk] = snapTitle;
                    } else {
                        waveMutIdxByTab[tk] = @(idx);
                    }
                }
            }
            if (wIdx + 1 < waves.count && (updatedTabUrls.count > 0 || waveMutIdxByTab.count > 0)) {
                BOOL laterUsesRefresh = NO;
                BOOL laterNeedsTitles = NO;
                NSMutableSet<NSString *> *tabsToRefresh = [NSMutableSet set];
                for (NSUInteger lw = wIdx + 1; lw < waves.count; lw++) {
                    for (NSNumber *lIdxN in waves[lw]) {
                        NSUInteger lIdx = lIdxN.unsignedIntegerValue;
                        NSString *tk = [NSString stringWithFormat:@"%@:%@", resolved[lIdx][@"window"], resolved[lIdx][@"tab"]];
                        if (waveMutIdxByTab[tk] != nil) {
                            laterUsesRefresh = YES;
                            [tabsToRefresh addObject:tk];
                            if (tabNeedsTitlesForWaveAndLater(waveMutIdxByTab[tk].unsignedIntegerValue)) laterNeedsTitles = YES;
                        }
                    }
                }
                if (laterUsesRefresh && deadline - nowMono() > 0) {
                    NSArray *curUrls = nil, *curNames = nil; int curAct = -1; NSString *rErr = nil;
                    if (aeListTabsTimeout(&curUrls, laterNeedsTitles ? &curNames : NULL, &curAct, MIN(10.0, deadline - nowMono()), &rErr)) {
                        NSMutableArray<NSArray *> *refreshBaseUpdates = [NSMutableArray array];
                        for (NSString *tk in tabsToRefresh) {
                            // G1/G2: Reuse tabShiftedInSnapshot on the mutating wave task so BOTH current and ALL later-wave search predicates are verified.
                            NSUInteger mIdx = waveMutIdxByTab[tk].unsignedIntegerValue;
                            int rw = [resolved[mIdx][@"window"] intValue], rt = [resolved[mIdx][@"tab"] intValue];
                            NSString *agreedUrl = nil;
                            if (tabShiftedInSnapshot(mIdx, curUrls, curNames, &agreedUrl)) {
                                [shiftedTabs addObject:tk];
                            } else if (agreedUrl.length > 0) {
                                updatedTabUrls[tk] = agreedUrl;
                                verifiedNavUrlByTab[tk] = agreedUrl;
                                [refreshBaseUpdates addObject:@[@(rw), @(rt), agreedUrl]];
                                if (curNames && rw >= 1 && (NSUInteger)rw <= curNames.count) {
                                    NSArray *wn = curNames[(NSUInteger)(rw - 1)];
                                    if (rt >= 1 && (NSUInteger)rt <= wn.count) updatedTabTitles[tk] = wn[(NSUInteger)(rt - 1)] ?: @"";
                                }
                            }
                        }
                        for (NSArray *upd in refreshBaseUpdates) {
                            int rw = [upd[0] intValue], rt = [upd[1] intValue];
                            if (rw >= 1 && (NSUInteger)rw <= baseUrls.count && rt >= 1 && (NSUInteger)rt <= baseUrls[(NSUInteger)(rw - 1)].count) {
                                baseUrls[(NSUInteger)(rw - 1)][(NSUInteger)(rt - 1)] = upd[2];
                            }
                        }
                    }
                }
                for (NSUInteger lw = wIdx + 1; lw < waves.count; lw++) {
                    for (NSNumber *lIdxN in waves[lw]) {
                        NSUInteger lIdx = lIdxN.unsignedIntegerValue;
                        NSString *tk = [NSString stringWithFormat:@"%@:%@", resolved[lIdx][@"window"], resolved[lIdx][@"tab"]];
                        if ([shiftedTabs containsObject:tk]) continue;
                        NSString *vE = resolved[lIdx][@"verifyExpr"] ?: @"";
                        NSString *nu = updatedTabUrls[tk];
                        NSString *nt = updatedTabTitles[tk] ?: @"";
                        NSString *ndl = resolved[lIdx][@"needle"] ?: @"";
                        NSString *mType = resolved[lIdx][@"matchType"] ?: @"url";
                        NSString *verifiedNav = verifiedNavUrlByTab[tk];
                        BOOL trusted = (verifiedNav.length > 0) || (ndl.length > 0 && ([mType isEqualToString:@"title"]
                            ? [nt.lowercaseString containsString:ndl]
                            : [nu.lowercaseString containsString:ndl]));
                        NSString *finalNu = verifiedNav.length > 0 ? verifiedNav : nu;
                        if (finalNu.length > 0 && trusted) {
                            resolved[lIdx][@"url"] = finalNu;
                            int lrw = [resolved[lIdx][@"window"] intValue], lrt = [resolved[lIdx][@"tab"] intValue];
                            if (lrw >= 1 && (NSUInteger)lrw <= baseUrls.count && lrt >= 1 && (NSUInteger)lrt <= baseUrls[(NSUInteger)(lrw - 1)].count) {
                                baseUrls[(NSUInteger)(lrw - 1)][(NSUInteger)(lrt - 1)] = finalNu;
                            }
                            if (verifiedNav.length > 0) {
                                // C1/C10/G2/G3: Always protect later waves with exact URL verification after verifiedNav.
                                resolved[lIdx][@"verifyExpr"] = buildUrlEqualsExpr(finalNu);
                            } else if (vE.length > 0) {
                                resolved[lIdx][@"verifyExpr"] = buildTabVerifyExpr(ndl, mType, finalNu, YES);
                            }
                        }
                    }
                }
            }
        }

        NSMutableArray *ordered = [NSMutableArray arrayWithCapacity:tasks.count];
        NSUInteger succeeded = 0, failed = 0;
        for (NSUInteger i = 0; i < tasks.count; i++) {
            NSDictionary *r = resultsMap[@(i)] ?: @{@"ok": @NO, @"index": @(i), @"error": @"Missing result"};
            if ([r[@"ok"] boolValue]) succeeded++; else failed++;
            [ordered addObject:r];
        }
        NSDictionary *resp = @{
            @"ok": (failed == 0) ? @YES : @NO,
            @"count": @(tasks.count),
            @"succeeded": @(succeeded),
            @"failed": @(failed),
            @"wallMs": @((long long)((nowMono() - tWall0) * 1000.0)),
            @"results": ordered,
        };
        if (failed == 0) return [CmdResult ok:jsonEncode(resp, YES)];
        CmdResult *partial = [CmdResult ok:jsonEncode(resp, YES)];
        partial.exitCode = 3;
        return partial;
    }

    if ([cmd isEqualToString:@"fetch"]) {
        NSMutableSet *bools = [NSMutableSet set];
        NSMutableDictionary *vals = [NSMutableDictionary dictionary];
        NSMutableDictionary *multi = [NSMutableDictionary dictionary];
        NSString *argErr = nil;
        NSMutableArray *pos = parseCmdArgs(args, 1, [NSSet set],
            [NSSet setWithArray:@[@"--header", @"--header-eval", @"--timeout", @"--max-body"]], YES, bools, vals, multi, &argErr);
        if (!pos) return [CmdResult fail:argErr code:1];
        if (pos.count < 2) return [CmdResult fail:@"Usage: safari-ctl fetch <target> <url1> [url2 ...] [--header K:V ...] [--header-eval K=JS ...] [--timeout 20] [--max-body 200000]" code:1];
        NSString *target = pos[0];
        NSArray *urls = [pos subarrayWithRange:NSMakeRange(1, pos.count - 1)];
        NSMutableDictionary *staticHeaders = [NSMutableDictionary dictionary];
        NSMutableDictionary *evalHeaders = [NSMutableDictionary dictionary];
        double timeoutSec = vals[@"--timeout"] ? [vals[@"--timeout"] doubleValue] : 20.0;
        NSInteger maxBody = vals[@"--max-body"] ? [vals[@"--max-body"] integerValue] : 200000;
        for (NSString *raw in (multi[@"--header"] ?: @[])) {
            NSRange sep = [raw rangeOfString:@":"];
            if (sep.location == NSNotFound || sep.location < 1) return [CmdResult fail:[NSString stringWithFormat:@"Expected --header \"Name: Value\", got: %@", raw] code:1];
            staticHeaders[[[raw substringToIndex:sep.location] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]]] =
                [[raw substringFromIndex:sep.location + 1] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        }
        for (NSString *raw in (multi[@"--header-eval"] ?: @[])) {
            NSRange eq = [raw rangeOfString:@"="];
            if (eq.location == NSNotFound || eq.location < 1) return [CmdResult fail:[NSString stringWithFormat:@"Expected KEY=JS, got: %@", raw] code:1];
            evalHeaders[[[raw substringToIndex:eq.location] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]]] = [raw substringFromIndex:eq.location + 1];
        }
        if (urls.count == 0) return [CmdResult fail:@"safari-ctl fetch requires at least one URL." code:1];

        NSString *token = [NSString stringWithFormat:@"__scFetch_%lld_%u", (long long)(nowMono() * 1e6), arc4random_uniform(1000000)];
        NSMutableArray *dynEntries = [NSMutableArray array];
        for (NSString *k in evalHeaders) {
            [dynEntries addObject:[NSString stringWithFormat:@"%@: (() => { try { const v = (%@); return v == null ? null : String(v); } catch (e) { return null; } })()",
                jsonStringLiteral(k), evalHeaders[k]]];
        }
        NSString *kickJs = [NSString stringWithFormat:
            @"(() => {\n"
            @"  const tok = %@; const urls = %@; const baseHeaders = %@; const dynHeaders = { %@ };\n"
            @"  const headers = Object.assign({}, baseHeaders);\n"
            @"  for (const [k, v] of Object.entries(dynHeaders)) { if (v !== null && v !== '') headers[k] = v; }\n"
            @"  const maxBody = %ld; const timeoutMs = %ld; const tAll = performance.now();\n"
            @"  const ac = typeof AbortController === 'function' ? new AbortController() : null;\n"
            @"  const timer = ac ? setTimeout(() => { try { ac.abort(); } catch (e) {} }, timeoutMs) : null;\n"
            @"  const stateObj = { _tok: tok, done: false, abort: () => { if (timer) clearTimeout(timer); if (ac) try { ac.abort(); } catch (e) {} } };\n"
            @"  window[tok] = stateObj;\n"
            @"  const readBounded = async (resp, limit) => {\n"
            @"    if (resp.body && typeof resp.body.getReader === 'function') {\n"
            @"      const reader = resp.body.getReader();\n"
            @"      const dec = new TextDecoder('utf-8', { fatal: false });\n"
            @"      let out = ''; let total = 0; let truncated = false;\n"
            @"      while (true) {\n"
            @"        const { done, value } = await reader.read();\n"
            @"        if (done) break;\n"
            @"        if (!value) continue;\n"
            @"        if (total + value.length > limit) {\n"
            @"          out += dec.decode(value.subarray(0, Math.max(0, limit - total)), { stream: true });\n"
            @"          truncated = true; try { await reader.cancel(); } catch (e) {} break;\n"
            @"        }\n"
            @"        total += value.length; out += dec.decode(value, { stream: true });\n"
            @"      }\n"
            @"      out += dec.decode(); return { text: out, truncated };\n"
            @"    }\n"
            @"    const full = await resp.text();\n"
            @"    return { text: full.slice(0, limit), truncated: full.length > limit };\n"
            @"  };\n"
            @"  Promise.all(urls.map(async (u) => {\n"
            @"    const t0 = performance.now();\n"
            @"    try {\n"
            @"      const opts = { method: 'GET', credentials: 'include', cache: 'no-store', headers };\n"
            @"      if (ac) opts.signal = ac.signal;\n"
            @"      const resp = await fetch(u, opts);\n"
            @"      const ct = resp.headers.get('content-type') || '';\n"
            @"      const { text, truncated } = await readBounded(resp, maxBody);\n"
            @"      let body = text; let parsedJson = false;\n"
            @"      if (!truncated && (/json/i.test(ct) || /^\\s*[\\{\\[]/.test(text))) { try { body = JSON.parse(text); parsedJson = true; } catch (e) {} }\n"
            @"      return { url: resp.url || u, status: resp.status, ok: resp.ok, ms: Math.round((performance.now() - t0) * 10) / 10, contentType: ct.split(';')[0].trim(), parsedJson, truncated, body };\n"
            @"    } catch (err) {\n"
            @"      return { url: u, status: 0, ok: false, ms: Math.round((performance.now() - t0) * 10) / 10, error: String(err && err.message || err) };\n"
            @"    }\n"
            @"  })).then(results => {\n"
            @"    if (timer) clearTimeout(timer);\n"
            @"    if (window[tok] !== stateObj) return;\n"
            @"    const authErrors = results.filter(r => r.status === 401 || r.status === 403).length;\n"
            @"    window[tok] = { _tok: tok, done: true, ok: results.every(r => r.ok), elapsedMs: Math.round((performance.now() - tAll) * 10) / 10, count: results.length, authErrors, results };\n"
            @"  });\n"
            @"  return 'started';\n"
            @"})()",
            jsonStringLiteral(token), jsonEncode(urls, NO), jsonEncode(staticHeaders, NO),
            [dynEntries componentsJoinedByString:@", "], (long)maxBody, (long)(timeoutSec * 1000.0)];

        double tWall0 = nowMono();
        int w = 1, t = 0, code = 0; NSString *err = nil, *verifyExpr = nil;
        BOOL kicked = NO;
        TabTarget ftt;
        BOOL fetchIsFixed = parseFixedTarget(target, &ftt);
        if (!fetchIsFixed && isInvalidFixedTarget(&ftt)) return [CmdResult fail:invalidFixedTargetError(target) code:1];
        uint32_t pinnedFetchWid = 0;
        double fetchPinDl = nowMono() + timeoutSec;
        if (fetchIsFixed && ftt.tab <= 0) {
            // F4/G8/N4: Pin `fetch active` to concrete W:T + window ID bounded by fetch timeout.
            __block int fIdx = 0;
            __block uint32_t fWid = 0;
            dispatch_sync(gAEQueue, ^{
                double qRem = fetchPinDl - nowMono();
                if (qRem <= 0) return;
                fIdx = aeGetCurrentTabIndexForWindowLockedWithTimeout(ftt.win, qRem);
                qRem = fetchPinDl - nowMono();
                if (fIdx > 0 && qRem > 0) fWid = aeGetWindowIdLockedWithTimeout(ftt.win, qRem);
            });
            if (nowMono() >= fetchPinDl) return [CmdResult fail:@"Timed out resolving active tab for fetch." code:2];
            if (fIdx <= 0 || fWid == 0) return [CmdResult fail:@"Could not resolve the active tab for fetch." code:2];
            pinnedFetchWid = fWid;
            target = [NSString stringWithFormat:@"%d:%d", ftt.win, fIdx];
        }
        if (!fetchIsFixed) {
            NSString *needleLower = target.lowercaseString;
            NSDictionary *spec = lookupSpeculativeTab(needleLower);
            if (spec) {
                int cw = [spec[@"win"] intValue], ct = [spec[@"tab"] intValue];
                NSString *specVerify = buildTabVerifyExpr(needleLower, spec[@"matchType"] ?: @"url", spec[@"url"] ?: @"", YES);
                NSString *kickMiss = uniqueSentinel(@"TAB_MISS");
                NSString *vKick = wrapVerifiedRawJS(specVerify, kickMiss, kickJs);
                NSString *sErr = nil; int sCode = 0; OSStatus sOs = noErr;
                double specRem = fetchPinDl - nowMono();
                if (specRem <= 0) return [CmdResult fail:@"Timed out before starting fetch." code:2];
                NSString *sRes = aeRunJSOnTabSyncEx(cw, ct, vKick, NO, MIN(15.0, specRem), &sErr, &sCode, &sOs);
                if (sRes && ![sRes isEqualToString:kickMiss]) {
                    atomic_fetch_add(&gTabCacheHits, 1);
                    [gStateLock lock];
                    putTabCacheEntry(needleLower, spec);
                    [gStateLock unlock];
                    w = cw; t = ct; verifyExpr = specVerify; kicked = YES;
                } else if (!sRes && !isMissingTabAEError(sOs)) {
                    return [CmdResult fail:sErr code:sCode];
                } else {
                    atomic_fetch_add(&gTabCacheMisses, 1);
                    invalidateTabCache();
                }
            }
        }
        if (!kicked) {
            if (fetchPinDl - nowMono() <= 0) return [CmdResult fail:@"Timed out before starting fetch." code:2];
            if (!resolveTargetVerifiedDeadlineEx(target, fetchPinDl, &w, &t, &verifyExpr, nil, nil, &err, &code)) return [CmdResult fail:err code:code];
            double kickRem = fetchPinDl - nowMono();
            if (kickRem <= 0) return [CmdResult fail:@"Timed out before starting fetch." code:2];
            NSString *kickMiss = uniqueSentinel(@"TAB_MISS");
            NSString *verifiedKick = wrapVerifiedRawJS(verifyExpr, kickMiss, kickJs);
            NSString *kickRes = aeRunJSOnTabSync(w, t, verifiedKick, NO, MIN(15.0, kickRem), &err, &code);
            if (!kickRes) return [CmdResult fail:err code:code];
            if (verifyExpr.length > 0 && [kickRes isEqualToString:kickMiss]) {
                invalidateTabCache();
                return [CmdResult fail:@"Tab identity changed before starting fetch." code:2];
            }
        }

        NSString *pollMiss = uniqueSentinel(@"TAB_MISS");
        NSString *pollInner = [NSString stringWithFormat:@"(() => { const k = %@; const s = window[k]; if (!s || s._tok !== k || !s.done) return ''; delete window[k]; const out = Object.assign({}, s); delete out._tok; return JSON.stringify(out); })()",
            jsonStringLiteral(token)];
        NSString *pollJs = wrapVerifiedRawJS(verifyExpr, pollMiss, pollInner);
        // G10: Token-scoped cleanup checks unique per-fetch `_tok` so it safely aborts and deletes window[token]
        // even when a SPA URL change triggered pollMiss on the same document, without touching unrelated tabs.
        NSString *abortJs = [NSString stringWithFormat:@"(() => { const k = %@; const s = window[k]; if (s && s._tok === k) { if (typeof s.abort === 'function') s.abort(); delete window[k]; return 'aborted'; } return ''; })()",
            jsonStringLiteral(token)];
        // C5: Reuse fetchPinDl as the poll deadline so total wall time stays within --timeout.
        double deadline = fetchPinDl;
        int attempt = 0;
        NSString *pollFailErr = nil;
        int pollFailCode = 0;
        while (1) {
            double rem = deadline - nowMono();
            if (rem <= 0) break;
            if (pinnedFetchWid > 0) {
                __block int curW = 0;
                dispatch_sync(gAEQueue, ^{
                    double qRem = deadline - nowMono();
                    if (qRem > 0) curW = aeFindWindowIndexByIdLockedWithTimeout(pinnedFetchWid, qRem);
                });
                if (curW <= 0) {
                    if (nowMono() >= deadline) break;
                    invalidateTabCache();
                    pollFailErr = @"Tab identity changed (window closed) during fetch.";
                    pollFailCode = 2;
                    break;
                }
                w = curW;
                rem = deadline - nowMono();
                if (rem <= 0) break;
            }
            NSString *raw = aeRunJSOnTabSync(w, t, pollJs, NO, MIN(10.0, rem), &err, &code);
            if (!raw) {
                pollFailErr = err;
                pollFailCode = code;
                break;
            }
            if (verifyExpr.length > 0 && [raw isEqualToString:pollMiss]) {
                aeRunJSOnTabSync(w, t, abortJs, NO, 5.0, nil, nil);
                invalidateTabCache();
                return [CmdResult fail:@"Tab identity changed during fetch." code:2];
            }
            if (raw.length > 0) {
                id parsedObj = jsonParse(raw);
                if (![parsedObj isKindOfClass:[NSDictionary class]]) return [CmdResult fail:@"Invalid JSON from fetch" code:3];
                NSMutableDictionary *parsed = [parsedObj mutableCopy];
                parsed[@"totalWallMs"] = @((long)((nowMono() - tWall0) * 1000.0));
                parsed[@"window"] = @(w);
                parsed[@"tab"] = @(t > 0 ? t : resolveActiveTabIndexCached(nil));
                return [CmdResult ok:jsonEncode(parsed, YES)];
            }
            if (nowMono() >= deadline) break;
            double sleepSec = MIN(MAX(0.0, deadline - nowMono()), MIN(0.12, 0.025 * pow(2.0, MIN(attempt, 2))));
            attempt++;
            if (sleepSec > 0) usleep((useconds_t)(sleepSec * 1e6));
        }
        // F3 + G10 + N-R4-5: Capture timeout flag before running abortJs so cleanup latency never masks pollFailErr.
        BOOL timedOut = (nowMono() >= deadline);
        aeRunJSOnTabSync(w, t, abortJs, NO, 5.0, nil, nil);
        if (pollFailErr && !timedOut) {
            return [CmdResult fail:pollFailErr code:pollFailCode ?: 2];
        }
        return [CmdResult fail:[NSString stringWithFormat:@"Timed out waiting for parallel fetch after %gs", timeoutSec] code:2];
    }

    if ([cmd isEqualToString:@"open"]) {
        NSMutableSet *bools = [NSMutableSet set];
        NSMutableDictionary *vals = [NSMutableDictionary dictionary];
        NSString *argErr = nil;
        NSMutableArray *pos = parseCmdArgs(args, 1,
            [NSSet setWithArray:@[@"--activate", @"--background", @"--wait", @"--snapshot", @"--compact", @"--interactive-only", @"--interactive"]],
            [NSSet setWithArray:@[@"--reuse", @"--wait-expr", @"--wait-text", @"--wait-until", @"--wait-selector", @"--settle", @"--timeout", @"--max-text", @"--max", @"--max-refs"]], NO, bools, vals, nil, &argErr);
        if (!pos) return [CmdResult fail:argErr code:1];
        BOOL settleImmediate = NO; NSString *optErr = nil, *waitTextVal = nil;
        if (!parseSafariSettle(vals, &settleImmediate, &optErr) || !resolveSafariWaitText(vals, &waitTextVal, &optErr)) {
            return [CmdResult fail:optErr code:1];
        }
        BOOL wantSnapshot = [bools containsObject:@"--snapshot"];
        BOOL compact = [bools containsObject:@"--compact"];
        if (!wantSnapshot && (vals[@"--max-text"] || vals[@"--max"] || vals[@"--max-refs"] ||
                              [bools containsObject:@"--interactive-only"] || [bools containsObject:@"--interactive"] ||
                              compact || [bools containsObject:@"--diff"])) {
            return [CmdResult fail:@"--max-text, --max-refs, --interactive-only, --compact and --diff require --snapshot on open" code:1];
        }
        if (pos.count < 1) return [CmdResult fail:@"Usage: safari-ctl open <url> [--reuse needle] [--activate] [--background] [--wait] [--wait-expr EXPR] [--wait-text|--wait-until STR] [--wait-selector CSS] [--settle immediate|adaptive] [--timeout SEC] [--snapshot [--compact] [--interactive-only] [--max-text N] [--max-refs N]]" code:1];
        if ([bools containsObject:@"--activate"] && [bools containsObject:@"--background"]) {
            return [CmdResult fail:@"Cannot combine --activate and --background" code:1];
        }
        NSString *url = pos[0];
        NSString *reuse = vals[@"--reuse"] ?: @"";
        BOOL hasWaitUntil = (vals[@"--wait-until"] != nil);
        NSString *waitExpr = buildWaitConditionExpr(vals[@"--wait-expr"], waitTextVal, vals[@"--wait-selector"]);
        BOOL needAdaptiveSettle = wantSnapshot && !settleImmediate && !hasWaitUntil;
        BOOL activate = [bools containsObject:@"--activate"];
        BOOL waitLoad = [bools containsObject:@"--wait"] || waitExpr.length > 0 || wantSnapshot;
        double waitTimeout = vals[@"--timeout"] ? [vals[@"--timeout"] doubleValue] : 15.0;
        NSString *launchErr = nil;
        if (!ensureSafariLaunchedOffQueue(&launchErr)) {
            return [CmdResult fail:launchErr ?: @"Failed to launch Safari" code:2];
        }
        int openLockFd = -1;
        if (activate) {
            NSString *lockErr = nil;
            openLockFd = acquireOsInputLock(&lockErr);
            if (openLockFd < 0) return [CmdResult fail:lockErr ?: @"Failed to acquire OS input lock for open" code:2];
        }
        int ow = 1, ot = 1;
        BOOL reused = NO;
        NSString *finalUrl = url;
        if (reuse.length > 0) {
            int rw = 0, rt = 0; NSString *ru = @"";
            if (resolveNeedleSync(reuse, &rw, &rt, &ru, nil, nil, nil)) {
                if (activate) {
                    __block BOOL fOk = NO; __block NSString *fErr = nil;
                    dispatch_sync(gAEQueue, ^{ fOk = aeFocusTabLocked(rw, rt, &fErr); });
                    if (!fOk) {
                        if (openLockFd >= 0) releaseOsInputLock(openLockFd);
                        return [CmdResult fail:[NSString stringWithFormat:@"Reused tab %d:%d but failed to activate Safari: %@", rw, rt, fErr ?: @"unknown error"] code:3];
                    }
                }
                ow = rw; ot = rt; reused = YES; finalUrl = ru ?: @"";
            }
        }
        if (!reused) {
            __block int nw = 1, nt = 1; __block BOOL ok = NO; __block NSString *err = nil;
            dispatch_sync(gAEQueue, ^{ ok = aeOpenTabLocked(url, activate, &nw, &nt, &err); });
            if (openLockFd >= 0) releaseOsInputLock(openLockFd);
            if (!ok) return [CmdResult fail:err ?: @"Failed to open tab" code:3];
            ow = nw; ot = nt;
            invalidateTabCache();
        } else if (openLockFd >= 0) {
            releaseOsInputLock(openLockFd);
        }
        if (waitLoad) {
            double dl = nowMono() + (waitTimeout > 0 ? waitTimeout : 15.0);
            NSString *expr = @"document.readyState === 'complete'";
            if (waitExpr.length > 0) {
                expr = (hasWaitUntil || settleImmediate)
                    ? [NSString stringWithFormat:@"(document.readyState === 'complete' && Boolean(%@))", waitExpr]
                    : waitExpr;
            }
            NSDictionary *vr = waitExprOnTabDeadlineEx(ow, ot, nil, nil, nil, nil, expr, dl, 0, nil, nil);
            __block NSString *committedUrl = @"";
            dispatch_sync(gAEQueue, ^{ committedUrl = aeGetTabPropLockedWithTimeout(ow, ot, 'pURL', 2.0); });
            if (committedUrl.length > 0) finalUrl = committedUrl;
            if (![vr[@"ok"] boolValue]) {
                return [CmdResult rawErr:jsonEncode(@{
                    @"ok": @NO,
                    @"reused": @(reused),
                    @"window": @(ow),
                    @"tab": @(ot),
                    @"url": finalUrl ?: @"",
                    @"timeout": vr[@"timeout"] ?: @YES,
                    @"waitedMs": vr[@"elapsedMs"] ?: @0,
                }, NO) code:2];
            }
            NSMutableDictionary *resp = [@{
                @"ok": @YES,
                @"reused": @(reused),
                @"window": @(ow),
                @"tab": @(ot),
                @"url": finalUrl ?: @"",
                @"waitedMs": vr[@"elapsedMs"] ?: @0,
            } mutableCopy];
            if (hasWaitUntil) resp[@"verified"] = @YES;
            if (wantSnapshot) {
                if (needAdaptiveSettle) {
                    // C2 + G1: settle post-load SPA/async renders before taking the snapshot.
                    NSDictionary *sr = waitExprOnTabDeadlineEx(ow, ot, nil, nil, nil, nil, settleExprJS(), MIN(dl, nowMono() + SETTLE_MAX_SEC), 0.008, nil, nil);
                    resp[@"settled"] = sr[@"ok"];
                    resp[@"settleMs"] = sr[@"elapsedMs"] ?: @0;
                } else {
                    resp[@"settled"] = @YES;
                    resp[@"settleMs"] = hasWaitUntil ? (vr[@"elapsedMs"] ?: @0) : @0;
                }
                NSString *sErr = nil; int sCode = 0;
                NSString *sRaw = evalRuntimeOnConcreteTab(ow, ot, snapshotCallJS(vals, bools), NO, 10.0, &sErr, &sCode);
                NSDictionary *snap = sRaw ? jsonParse(sRaw) : nil;
                if ([snap isKindOfClass:[NSDictionary class]]) {
                    if (compact && [snap[@"compact"] isKindOfClass:[NSString class]]) {
                        NSString *un = ![resp[@"settled"] boolValue] ? @" [unsettled]" : @"";
                        return [CmdResult ok:[NSString stringWithFormat:@"tab:%d:%d%@\n%@", ow, ot, un, snap[@"compact"]]];
                    }
                    resp[@"snapshot"] = snap;
                } else {
                    resp[@"snapshot"] = [NSNull null];
                    resp[@"snapshotError"] = sErr ?: @"Invalid JSON from snapshot";
                }
            }
            return [CmdResult ok:jsonEncode(resp, YES)];
        }
        return [CmdResult ok:jsonEncode(@{@"ok": @YES, @"reused": @(reused), @"window": @(ow), @"tab": @(ot), @"url": finalUrl ?: @""}, YES)];
    }

    if ([cmd isEqualToString:@"focus"]) {
        NSMutableSet *bools = [NSMutableSet set];
        NSString *argErr = nil;
        NSMutableArray *pos = parseCmdArgs(args, 1, [NSSet setWithArray:@[@"--background"]], [NSSet set], YES, bools, nil, nil, &argErr);
        if (!pos) return [CmdResult fail:argErr code:1];
        if (pos.count < 1) return [CmdResult fail:@"Usage: safari-ctl focus <target> [--background]" code:1];
        BOOL bg = [bools containsObject:@"--background"];
        int w = 1, t = 0, code = 0; NSString *err = nil;
        if (!resolveTargetConcrete(pos[0], &w, &t, &err, &code)) return [CmdResult fail:err code:code];
        int lockFd = -1;
        if (!bg || t > 0) {
            NSString *lockErr = nil;
            lockFd = acquireOsInputLock(&lockErr);
            if (lockFd < 0) return [CmdResult fail:lockErr ?: @"Failed to acquire OS input lock for focus" code:2];
        }
        __block BOOL ok = NO; __block NSString *u = @"", *title = @"";
        __block int reportTab = t;
        __block NSString *fErr = nil;
        dispatch_sync(gAEQueue, ^{
            ok = bg ? aeSelectTabLocked(w, t, &fErr) : aeFocusTabLocked(w, t, &fErr);
            if (ok) {
                u = aeGetTabPropLocked(w, t, 'pURL');
                title = aeGetTabPropLocked(w, t, 'pnam');
                if (reportTab <= 0) reportTab = aeGetCurrentTabIndexForWindowLocked(w);
            }
        });
        if (!bg && ok && AXIsProcessTrusted()) {
            (void)raiseSafariWindowAndReadWebArea(currentSafariPidSync(), w, title, NO, YES, NULL, nil);
        }
        if (lockFd >= 0) releaseOsInputLock(lockFd);
        if (!ok) return [CmdResult fail:fErr ?: @"Focus failed" code:3];
        if (w == 1 && reportTab > 0 && u.length > 0) {
            [gStateLock lock];
            gActiveTabIdx = reportTab;
            gActiveTabUrl = [u copy];
            gActiveTabAt = nowMono();
            [gStateLock unlock];
        }
        return [CmdResult ok:jsonEncode(@{@"ok": @YES, @"background": @(bg), @"window": @(w), @"tab": @(reportTab > 0 ? reportTab : 1), @"url": u, @"title": title}, YES)];
    }

    if ([cmd isEqualToString:@"back"] || [cmd isEqualToString:@"forward"] || [cmd isEqualToString:@"reload"]) {
        NSString *argErr = nil;
        NSMutableArray *pos = parseCmdArgs(args, 1, [NSSet set], [NSSet set], YES, [NSMutableSet set], nil, nil, &argErr);
        if (!pos) return [CmdResult fail:argErr code:1];
        if (pos.count < 1) return [CmdResult fail:[NSString stringWithFormat:@"Usage: safari-ctl %@ <target>", cmd] code:1];
        NSString *js = [cmd isEqualToString:@"back"] ? @"history.back(); location.href" : ([cmd isEqualToString:@"forward"] ? @"history.forward(); location.href" : @"location.reload(); location.href");
        int w = 1, t = 0, code = 0; NSString *err = nil;
        NSString *u = evalRawTarget(pos[0], js, NO, 15.0, &w, &t, &err, &code);
        if (!u) return [CmdResult fail:err code:code];
        if (![cmd isEqualToString:@"reload"]) invalidateTabCache();
        else clearRuntimeLoadedForTab(w, t);
        int reportTab = (t > 0) ? t : resolveActiveTabIndexCached(u);
        return [CmdResult ok:jsonEncode(@{@"ok": @YES, @"action": cmd, @"window": @(w), @"tab": @(reportTab), @"url": u}, YES)];
    }

    if ([cmd isEqualToString:@"close"]) {
        NSMutableSet *bools = [NSMutableSet set];
        NSString *argErr = nil;
        NSMutableArray *pos = parseCmdArgs(args, 1, [NSSet setWithArray:@[@"--force"]], [NSSet set], YES, bools, nil, nil, &argErr);
        if (!pos) return [CmdResult fail:argErr code:1];
        if (pos.count < 1) return [CmdResult fail:@"Usage: safari-ctl close <target> [--force]" code:1];
        NSString *target = pos[0];
        if (target.length == 0) {
            return [CmdResult fail:@"Empty target is not allowed for close. Pass W:T, a URL substring, or \"active --force\"." code:1];
        }
        BOOL force = [bools containsObject:@"--force"];
        if ([target isEqualToString:@"active"] && !force) {
            return [CmdResult rawErr:jsonEncode(@{
                @"ok": @NO, @"blocked": @YES, @"reason": @"CLOSE_ACTIVE_GUARD",
                @"error": @"Refusing to close active tab without --force. Pass W:T, a URL substring, or --force."
            }, NO) code:4];
        }
        NSCharacterSet *nonDigits = [[NSCharacterSet decimalDigitCharacterSet] invertedSet];
        if (!force && [target rangeOfCharacterFromSet:nonDigits].location == NSNotFound) {
            return [CmdResult rawErr:jsonEncode(@{
                @"ok": @NO, @"blocked": @YES, @"reason": @"CLOSE_NUMERIC_TARGET_GUARD",
                @"error": [NSString stringWithFormat:@"Refusing bare numeric close target '%@' (would match as URL substring). Pass W:T (e.g. 1:%@) or a unique URL/title substring.", target, target]
            }, NO) code:4];
        }
        TabTarget closeTt;
        BOOL closeIsNeedle = !parseFixedTarget(target, &closeTt);
        if (closeIsNeedle && isInvalidFixedTarget(&closeTt)) {
            return [CmdResult fail:invalidFixedTargetError(target) code:1];
        }
        int w = 1, t = 0, code = 0; NSString *err = nil, *expectedUrl = nil;
        if (closeIsNeedle && !force) {
            NSString *listErr = nil;
            NSArray<NSDictionary *> *matches = listTabsSync(target, &listErr);
            if (!matches) return [CmdResult fail:listErr ?: @"Failed to list Safari tabs" code:2];
            if (matches.count == 0) {
                return [CmdResult fail:[NSString stringWithFormat:@"No open Safari tab matches: %@", target] code:2];
            }
            if (matches.count > 1) {
                NSMutableArray *preview = [NSMutableArray array];
                for (NSUInteger i = 0; i < matches.count && i < 5; i++) {
                    NSDictionary *m = matches[i];
                    [preview addObject:[NSString stringWithFormat:@"%@:%@ %@", m[@"window"], m[@"tab"], m[@"url"] ?: @""]];
                }
                return [CmdResult rawErr:jsonEncode(@{
                    @"ok": @NO, @"blocked": @YES, @"ambiguous": @YES, @"reason": @"CLOSE_AMBIGUOUS_TARGET",
                    @"count": @(matches.count), @"matches": preview,
                    @"error": [NSString stringWithFormat:@"Refusing to close ambiguous target '%@' (%lu matching tabs). Pass exact W:T or --force.", target, (unsigned long)matches.count]
                }, NO) code:4];
            }
            NSDictionary *only = matches[0];
            w = [only[@"window"] intValue];
            t = [only[@"tab"] intValue];
            expectedUrl = only[@"url"] ?: @"";
        } else {
            if (!resolveTargetVerified(target, &w, &t, nil, &expectedUrl, &err, &code)) return [CmdResult fail:err code:code];
        }
        NSString *closeLockErr = nil;
        int closeLockFd = acquireOsInputLock(&closeLockErr);
        if (closeLockFd < 0) return [CmdResult fail:closeLockErr ?: @"Failed to acquire OS input lock for close" code:2];
        NSString *closeNeedle = closeIsNeedle ? target.lowercaseString : nil;
        __block BOOL ok = NO, blockedActive = NO, activeLookupFailed = NO, urlChanged = NO;
        __block NSString *u = @"", *title = @"";
        __block int reportTab = t;
        __block NSString *cErr = nil;
        dispatch_sync(gAEQueue, ^{
            // H6: Fetch title BEFORE active-tab check so only curTab + pURL run before aeCloseTabLocked
            title = aeGetTabPropLocked(w, t, 'pnam');
            int curTab = aeGetCurrentTabIndexLocked();
            // H6: Fail closed when active tab index cannot be determined without --force!
            if (!force && curTab < 1) {
                activeLookupFailed = YES;
                return;
            }
            if (!force && w == 1 && (t <= 0 || t == curTab)) {
                blockedActive = YES;
                return;
            }
            u = aeGetTabPropLocked(w, t, 'pURL');
            if (expectedUrl.length > 0) {
                if (![u isEqualToString:expectedUrl]) { urlChanged = YES; return; }
            } else if (closeIsNeedle && closeNeedle.length > 0) {
                if (![u.lowercaseString containsString:closeNeedle] && ![title.lowercaseString containsString:closeNeedle]) {
                    urlChanged = YES;
                    return;
                }
            }
            if (reportTab <= 0) reportTab = curTab;
            ok = aeCloseTabLocked(w, t, &cErr);
        });
        releaseOsInputLock(closeLockFd);
        if (activeLookupFailed) {
            return [CmdResult fail:@"Cannot verify active Safari tab; refusing to close without --force." code:2];
        }
        if (urlChanged) {
            invalidateTabCache();
            return [CmdResult fail:@"Target tab URL changed before close; refusing to close wrong tab." code:2];
        }
        if (blockedActive) {
            return [CmdResult rawErr:jsonEncode(@{
                @"ok": @NO, @"blocked": @YES, @"reason": @"CLOSE_ACTIVE_GUARD",
                @"error": @"Resolved target is the active tab; refusing to close without --force."
            }, NO) code:4];
        }
        if (!ok) return [CmdResult fail:cErr ?: @"Close failed" code:3];
        invalidateTabCache();
        return [CmdResult ok:jsonEncode(@{@"ok": @YES, @"closed": @YES, @"window": @(w), @"tab": @(reportTab > 0 ? reportTab : 1), @"url": u, @"title": title}, YES)];
    }

    if ([cmd isEqualToString:@"net"]) {
        NSMutableSet *bools = [NSMutableSet set];
        NSMutableDictionary *vals = [NSMutableDictionary dictionary];
        NSString *argErr = nil;
        NSMutableArray *pos = parseCmdArgs(args, 1, [NSSet setWithArray:@[@"--capture-bodies", @"--clear"]],
            [NSSet setWithArray:@[@"--max", @"--filter"]], YES, bools, vals, nil, &argErr);
        if (!pos) return [CmdResult fail:argErr code:1];
        if (pos.count < 2) return [CmdResult fail:@"Usage: safari-ctl net <target> <start|read|stop|clear> [--max 200] [--capture-bodies] [--filter STR] [--clear]" code:1];
        NSString *target = pos[0], *action = pos[1];
        NSInteger maxEntries = vals[@"--max"] ? [vals[@"--max"] integerValue] : 200;
        BOOL captureBodies = [bools containsObject:@"--capture-bodies"];
        BOOL clearAfter = [bools containsObject:@"--clear"];
        NSString *filter = vals[@"--filter"] ?: @"";
        BOOL isMut = ![action isEqualToString:@"read"] || clearAfter;
        NSString *call = [NSString stringWithFormat:@"window.__sctl.net(%@, %@)",
            jsonStringLiteral(action),
            jsonEncode(@{@"max": @(maxEntries), @"captureBodies": @(captureBodies), @"filter": filter, @"clear": @(clearAfter)}, NO)];
        NSString *err = nil; int code = 0;
        NSString *raw = evalRuntimeTarget(target, call, NO, isMut, 15.0, NULL, NULL, &err, &code);
        if (!raw) return [CmdResult fail:err code:code];
        NSDictionary *parsed = jsonParse(raw);
        if (![parsed isKindOfClass:[NSDictionary class]]) return [CmdResult fail:@"Invalid JSON from net" code:3];
        if (![parsed[@"ok"] boolValue]) return [CmdResult rawErr:jsonEncode(parsed, NO) code:1];
        return [CmdResult ok:jsonEncode(parsed, YES)];
    }

    if ([cmd isEqualToString:@"wait-download"]) {
        NSMutableSet *bools = [NSMutableSet set];
        NSMutableDictionary *vals = [NSMutableDictionary dictionary];
        NSString *argErr = nil;
        NSMutableArray *pos = parseCmdArgs(args, 1, [NSSet set],
            [NSSet setWithArray:@[@"--dir", @"--timeout", @"--since-ms", @"--glob"]], NO, bools, vals, nil, &argErr);
        if (!pos) return [CmdResult fail:argErr code:1];
        NSString *dir = vals[@"--dir"] ? resolveFilePath(vals[@"--dir"], cwd) : [NSHomeDirectory() stringByAppendingPathComponent:@"Downloads"];
        double timeoutSec = vals[@"--timeout"] ? [vals[@"--timeout"] doubleValue] : 30.0;
        double sinceEpoch = vals[@"--since-ms"] ? ([vals[@"--since-ms"] doubleValue] / 1000.0) : ([[NSDate date] timeIntervalSince1970] - 2.0);
        NSString *globPat = vals[@"--glob"] ?: @"";
        NSFileManager *fm = [NSFileManager defaultManager];
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:dir isDirectory:&isDir] || !isDir) {
            return [CmdResult fail:[NSString stringWithFormat:@"Download directory not found: %@", dir] code:2];
        }
        double t0 = nowMono();
        double deadline = t0 + (timeoutSec > 0 ? timeoutSec : 30.0);
        // Track (inode, size, mtime) per filename; require 3 consecutive stable polls (~240ms) and no sibling .download/.part (M12)
        NSMutableDictionary<NSString *, NSDictionary *> *tracked = [NSMutableDictionary dictionary];
        while (1) {
            NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:dir error:nil] ?: @[];
            NSSet<NSString *> *itemSet = [NSSet setWithArray:items];
            NSMutableSet<NSString *> *seenThisPass = [NSMutableSet set];
            for (NSString *name in items) {
                if ([name hasPrefix:@"."]) continue;
                NSString *low = name.lowercaseString;
                if ([low hasSuffix:@".download"] || [low hasSuffix:@".crdownload"] || [low hasSuffix:@".part"] || [low hasSuffix:@".tmp"]) continue;
                if ([itemSet containsObject:[name stringByAppendingString:@".download"]] ||
                    [itemSet containsObject:[name stringByAppendingString:@".crdownload"]] ||
                    [itemSet containsObject:[name stringByAppendingString:@".part"]]) continue;
                if (globPat.length > 0 && fnmatch(globPat.UTF8String, name.UTF8String, FNM_CASEFOLD) != 0) continue;
                NSString *full = [dir stringByAppendingPathComponent:name];
                struct stat fst;
                if (lstat(full.UTF8String, &fst) != 0 || !S_ISREG(fst.st_mode)) continue;
                double mtime = (double)fst.st_mtimespec.tv_sec + (double)fst.st_mtimespec.tv_nsec / 1e9;
                if (mtime < sinceEpoch) continue;
                long long sz = (long long)fst.st_size;
                unsigned long long ino = (unsigned long long)fst.st_ino;
                [seenThisPass addObject:name];
                NSDictionary *prev = tracked[name];
                if (prev &&
                    [prev[@"ino"] unsignedLongLongValue] == ino &&
                    [prev[@"sz"] longLongValue] == sz &&
                    fabs([prev[@"mt"] doubleValue] - mtime) < 1e-6 &&
                    sz > 0) {
                    int cnt = [prev[@"cnt"] intValue] + 1;
                    tracked[name] = @{@"ino": @(ino), @"sz": @(sz), @"mt": @(mtime), @"cnt": @(cnt)};
                    if (cnt >= 3) {
                        return [CmdResult ok:jsonEncode(@{
                            @"ok": @YES,
                            @"path": full,
                            @"name": name,
                            @"size": @(sz),
                            @"elapsedMs": @((long)((nowMono() - t0) * 1000.0)),
                        }, YES)];
                    }
                } else {
                    tracked[name] = @{@"ino": @(ino), @"sz": @(sz), @"mt": @(mtime), @"cnt": @0};
                }
            }
            for (NSString *k in [tracked.allKeys copy]) {
                if (![seenThisPass containsObject:k]) [tracked removeObjectForKey:k];
            }
            if (nowMono() >= deadline) {
                return [CmdResult rawErr:jsonEncode(@{@"ok": @NO, @"timeout": @YES, @"dir": dir, @"elapsedMs": @((long)((nowMono() - t0) * 1000.0))}, NO) code:2];
            }
            usleep(40000);
        }
    }

    if ([cmd isEqualToString:@"hover"] || [cmd isEqualToString:@"click-os"]) {
        BOOL isClickOs = [cmd isEqualToString:@"click-os"];
        NSMutableSet *bools = [NSMutableSet set];
        NSString *argErr = nil;
        NSSet *allowedBools = isClickOs
            ? [NSSet setWithArray:@[@"--css", @"--text", @"--literal", @"--strict", @"--allow-submit", @"--double", @"--right", @"--activate", @"--no-activate"]]
            : [NSSet setWithArray:@[@"--css", @"--text", @"--literal", @"--strict", @"--activate", @"--no-activate"]];
        NSMutableArray *pos = parseCmdArgs(args, 1, allowedBools, [NSSet set], YES, bools, nil, nil, &argErr);
        if (!pos) return [CmdResult fail:argErr code:1];
        if (pos.count < 2) {
            NSString *usage = isClickOs
                ? @"Usage: safari-ctl click-os <target> <@eN|text|css> [--css] [--literal|--text] [--strict] [--double] [--right] [--allow-submit] [--activate]"
                : @"Usage: safari-ctl hover <target> <@eN|text|css> [--css] [--literal|--text] [--strict] [--activate]";
            return [CmdResult fail:usage code:1];
        }
        if ([bools containsObject:@"--activate"] && [bools containsObject:@"--no-activate"]) {
            return [CmdResult fail:@"Cannot combine --activate and --no-activate" code:1];
        }
        NSString *target = pos[0], *query = pos[1];
        BOOL isCss = [bools containsObject:@"--css"];
        BOOL literalText = [bools containsObject:@"--text"] || [bools containsObject:@"--literal"];
        BOOL strict = [bools containsObject:@"--strict"];
        BOOL allowSubmit = [bools containsObject:@"--allow-submit"];
        BOOL doubleClick = [bools containsObject:@"--double"];
        BOOL rightClick = [bools containsObject:@"--right"];
        BOOL activate = [bools containsObject:@"--activate"];

        // Background DOM hover by default: zero focus steal, zero OS cursor hijack, no AX needed.
        if (!isClickOs && !activate) {
            NSString *hoverCall = [NSString stringWithFormat:@"window.__sctl.locateForOs(%@, %@, false, %@)",
                jsonStringLiteral(query), isCss ? @"true" : @"false",
                jsonEncode(@{@"literalText": @(literalText), @"strict": @(strict), @"checkSubmit": @NO, @"dispatchHover": @YES}, NO)];
            NSString *err = nil; int code = 0;
            NSString *raw = evalRuntimeTarget(target, hoverCall, NO, YES, 15.0, NULL, NULL, &err, &code);
            if (!raw) return [CmdResult fail:err code:code];
            NSDictionary *vr = jsonParse(raw);
            if (![vr isKindOfClass:[NSDictionary class]]) return [CmdResult fail:@"Invalid JSON from locateForOs" code:3];
            if (![vr[@"ok"] boolValue]) {
                int rc = ([vr[@"blocked"] boolValue] || [vr[@"ambiguous"] boolValue]) ? 4 : 3;
                return [CmdResult rawErr:jsonEncode(vr, NO) code:rc];
            }
            return [CmdResult ok:jsonEncode(@{
                @"ok": @YES,
                @"action": @"hover",
                @"label": vr[@"label"] ?: @"",
                @"tag": vr[@"tag"] ?: @"",
                @"trusted": @NO,
            }, YES)];
        }

        if (!AXIsProcessTrusted()) {
            return [CmdResult fail:@"Accessibility permission required for OS pointer input (AXIsProcessTrusted == false)" code:2];
        }

        // 1. Acquire cross-daemon OS input lock BEFORE resolving/pre-checking so background screenshot tab switches cannot race with active target!
        NSString *lockErr = nil;
        int lockFd = acquireOsInputLock(&lockErr);
        if (lockFd < 0) return [CmdResult fail:lockErr ?: @"OS input lock failed" code:2];

        // 2. Pre-check element + SUBMIT_GUARD BEFORE focusing or stealing window focus!
        int w = 1, t = 0, code = 0; NSString *err = nil, *verifyExpr = nil;
        if (!resolveTargetVerified(target, &w, &t, &verifyExpr, nil, &err, &code)) {
            releaseOsInputLock(lockFd);
            return [CmdResult fail:err code:code];
        }
        NSString *preCall = [NSString stringWithFormat:@"window.__sctl.locateForOs(%@, %@, %@, %@)",
            jsonStringLiteral(query), isCss ? @"true" : @"false", allowSubmit ? @"true" : @"false",
            jsonEncode(@{@"literalText": @(literalText), @"strict": @(strict), @"checkSubmit": @(isClickOs), @"dispatchHover": @NO}, NO)];
        NSString *preRaw = evalRuntimeOnVerifiedTab(w, t, verifyExpr, preCall, NO, 15.0, &err, &code);
        if (!preRaw) { releaseOsInputLock(lockFd); return [CmdResult fail:err code:code]; }
        NSDictionary *preVr = jsonParse(preRaw);
        if (![preVr isKindOfClass:[NSDictionary class]]) { releaseOsInputLock(lockFd); return [CmdResult fail:@"Invalid JSON from locateForOs" code:3]; }
        if (![preVr[@"ok"] boolValue]) {
            releaseOsInputLock(lockFd);
            int rc = ([preVr[@"blocked"] boolValue] || [preVr[@"ambiguous"] boolValue]) ? 4 : 3;
            return [CmdResult rawErr:jsonEncode(preVr, NO) code:rc];
        }

        // 3. Focus & raise exact window, verify focus, then RE-MEASURE under lock (H4)!
        pid_t safariPid = currentSafariPidSync();
        BOOL shouldRestore = isClickOs && !activate;
        pid_t prevFrontPid = shouldRestore ? frontmostAppPid() : 0;
        CGPoint prevCursor = CGPointZero;
        BOOL hasPrevCursor = shouldRestore && currentCursorLocation(&prevCursor);
        __block BOOL didMoveCursor = NO;
        __block BOOL didActivate = NO;
        BOOL (^restoreAndUnlock)(BOOL) = ^BOOL(BOOL settled) {
            BOOL restored = NO;
            if (shouldRestore) {
                restored = restoreOsFocusAndCursor(prevFrontPid, safariPid, didMoveCursor && hasPrevCursor, prevCursor, settled, didActivate);
            }
            releaseOsInputLock(lockFd);
            return restored;
        };

        __block BOOL focusOk = YES;
        __block NSString *titleHint = @"", *focusErr = nil;
        __block uint32_t expectedWid = 0;
        __block int expectedTab = t;
        CGRect webArea = CGRectZero;
        dispatch_sync(gAEQueue, ^{
            focusOk = aeFocusTabLocked(w, t, &focusErr);
            if (focusOk) {
                didActivate = YES;
                titleHint = aeGetTabPropLocked(w, t, 'pnam');
                expectedWid = aeGetWindowIdLocked(w);
                if (expectedTab <= 0) expectedTab = aeGetCurrentTabIndexForWindowLocked(w);
            }
        });
        if (!focusOk) {
            (void)restoreAndUnlock(NO);
            return [CmdResult fail:focusErr ?: @"Failed to focus Safari tab before OS pointer action" code:2];
        }
        NSString *raiseErr = nil;
        if (!raiseSafariWindowAndReadWebArea(safariPid, w, titleHint, YES, YES, &webArea, &raiseErr)) {
            (void)restoreAndUnlock(NO);
            return [CmdResult fail:raiseErr ?: @"Failed to raise and verify target Safari window" code:2];
        }
        if (isClickOs && expectedWid == 0) {
            (void)restoreAndUnlock(NO);
            return [CmdResult fail:@"Could not verify target Safari window ID before OS click; aborting." code:2];
        }
        if (expectedWid > 0) {
            // F2 + G9: Refresh AE z-order window index after AXRaise; for OS clicks require target window to be frontmost (#1).
            __block int refreshedW = 0;
            dispatch_sync(gAEQueue, ^{ refreshedW = aeFindWindowIndexByIdLocked(expectedWid); });
            if (refreshedW <= 0 || (isClickOs && refreshedW != 1)) {
                (void)restoreAndUnlock(NO);
                return [CmdResult fail:[NSString stringWithFormat:@"Target Safari window (id=%u) is not frontmost after AXRaise (z-index=%d); aborting OS pointer action.", expectedWid, refreshedW] code:2];
            }
            w = refreshedW;
        }
        if (isClickOs && !isSafariFrontmost(safariPid)) {
            (void)restoreAndUnlock(NO);
            return [CmdResult fail:@"Safari is not frontmost after activation; aborting OS click to avoid clicking another app." code:2];
        }
        // Re-measure element live UNDER the lock with hit-point check before posting CGEvent!
        NSString *liveCall = [NSString stringWithFormat:@"window.__sctl.locateForOs(%@, %@, %@, %@)",
            jsonStringLiteral(query), isCss ? @"true" : @"false", allowSubmit ? @"true" : @"false",
            jsonEncode(@{@"literalText": @(literalText), @"strict": @(strict), @"checkSubmit": @(isClickOs), @"dispatchHover": @(!isClickOs), @"checkHitPoint": @(isClickOs)}, NO)];
        NSString *raw = evalRuntimeOnVerifiedTab(w, t, verifyExpr, liveCall, NO, 10.0, &err, &code);
        if (!raw) { (void)restoreAndUnlock(NO); return [CmdResult fail:err code:code]; }
        NSDictionary *vr = jsonParse(raw);
        if (![vr isKindOfClass:[NSDictionary class]] || ![vr[@"ok"] boolValue]) {
            (void)restoreAndUnlock(NO);
            int rc = ([vr isKindOfClass:[NSDictionary class]] && ([vr[@"blocked"] boolValue] || [vr[@"ambiguous"] boolValue])) ? 4 : 3;
            return [CmdResult rawErr:jsonEncode(vr ?: @{@"ok": @NO, @"error": @"locateForOs failed under lock"}, NO) code:rc];
        }

        uint32_t wid = 0; CGRect wb = CGRectZero; NSString *winErr = nil;
        if (!findSafariWindowInfo(safariPid, w, expectedWid, titleHint, YES, &wid, &wb, &winErr)) {
            (void)restoreAndUnlock(NO);
            return [CmdResult fail:winErr ?: @"No matching on-screen Safari window found" code:2];
        }
        CGPoint screenPt = CGPointZero; NSString *ptErr = nil;
        if (!viewportToScreenPointChecked(wb, YES, webArea, vr, &screenPt, &ptErr)) {
            (void)restoreAndUnlock(NO);
            return [CmdResult fail:ptErr ?: @"Target point outside Safari viewport" code:3];
        }
        if (isClickOs) {
            __block int frontW = 0, activeT = 0;
            dispatch_sync(gAEQueue, ^{
                frontW = aeFindWindowIndexByIdLocked(expectedWid);
                if (frontW == 1) activeT = aeGetCurrentTabIndexForWindowLocked(1);
            });
            if (!isSafariFrontmost(safariPid) || frontW != 1 || expectedTab <= 0 || activeT != expectedTab) {
                (void)restoreAndUnlock(NO);
                return [CmdResult fail:@"Target Safari window or active tab changed before OS click; aborting." code:2];
            }
        }
        didMoveCursor = YES;
        BOOL posted = isClickOs ? cgClickAt(screenPt, rightClick, doubleClick) : cgMoveTo(screenPt);
        BOOL focusRestored = restoreAndUnlock(posted);
        if (!posted) return [CmdResult fail:@"CGEvent posting failed" code:3];

        NSMutableDictionary *resp = [@{
            @"ok": @YES,
            @"action": cmd,
            @"label": vr[@"label"] ?: @"",
            @"tag": vr[@"tag"] ?: @"",
            @"screenX": @(llround(screenPt.x)),
            @"screenY": @(llround(screenPt.y)),
            @"windowId": @(wid),
            @"webAreaMeasured": @YES,
            @"trusted": @YES,
        } mutableCopy];
        if (shouldRestore && prevFrontPid > 0 && prevFrontPid != safariPid) resp[@"focusRestored"] = @(focusRestored);
        return [CmdResult ok:jsonEncode(resp, YES)];
    }

    if ([cmd isEqualToString:@"drag"]) {
        NSMutableSet *bools = [NSMutableSet set];
        NSMutableDictionary *vals = [NSMutableDictionary dictionary];
        NSString *argErr = nil;
        NSMutableArray *pos = parseCmdArgs(args, 1, [NSSet setWithArray:@[@"--css", @"--activate"]],
            [NSSet setWithArray:@[@"--steps"]], YES, bools, vals, nil, &argErr);
        if (!pos) return [CmdResult fail:argErr code:1];
        if (pos.count < 3) return [CmdResult fail:@"Usage: safari-ctl drag <target> <from> <to> [--css] [--steps 12] [--activate]" code:1];
        if (!AXIsProcessTrusted()) return [CmdResult fail:@"Accessibility permission required for OS drag (AXIsProcessTrusted == false)" code:2];
        NSString *target = pos[0], *fromQ = pos[1], *toQ = pos[2];
        BOOL isCss = [bools containsObject:@"--css"];
        BOOL keepFocus = [bools containsObject:@"--activate"];
        int steps = vals[@"--steps"] ? [vals[@"--steps"] intValue] : 12;
        int w = 1, t = 0, code = 0; NSString *err = nil, *verifyExpr = nil;
        if (!resolveTargetVerified(target, &w, &t, &verifyExpr, nil, &err, &code)) return [CmdResult fail:err code:code];

        NSString *lockErr = nil;
        int lockFd = acquireOsInputLock(&lockErr);
        if (lockFd < 0) return [CmdResult fail:lockErr ?: @"OS input lock failed" code:2];

        pid_t safariPid = currentSafariPidSync();
        pid_t prevFrontPid = !keepFocus ? frontmostAppPid() : 0;
        CGPoint prevCursor = CGPointZero;
        BOOL hasPrevCursor = !keepFocus && currentCursorLocation(&prevCursor);
        __block BOOL didMoveCursor = NO;
        __block BOOL didActivate = NO;
        BOOL (^restoreAndUnlock)(BOOL) = ^BOOL(BOOL settled) {
            BOOL restored = NO;
            if (!keepFocus) {
                restored = restoreOsFocusAndCursor(prevFrontPid, safariPid, didMoveCursor && hasPrevCursor, prevCursor, settled, didActivate);
            }
            releaseOsInputLock(lockFd);
            return restored;
        };

        __block BOOL focusOk = NO;
        __block NSString *titleHint = @"", *focusErr = nil;
        __block uint32_t expectedWid = 0;
        __block int expectedTab = t;
        dispatch_sync(gAEQueue, ^{
            focusOk = aeFocusTabLocked(w, t, &focusErr);
            if (focusOk) {
                didActivate = YES;
                titleHint = aeGetTabPropLocked(w, t, 'pnam');
                expectedWid = aeGetWindowIdLocked(w);
                if (expectedTab <= 0) expectedTab = aeGetCurrentTabIndexForWindowLocked(w);
            }
        });
        if (!focusOk) {
            (void)restoreAndUnlock(NO);
            return [CmdResult fail:focusErr ?: @"Failed to focus Safari for drag" code:2];
        }
        CGRect webArea = CGRectZero; NSString *raiseErr = nil;
        BOOL hasWebArea = raiseSafariWindowAndReadWebArea(safariPid, w, titleHint, YES, YES, &webArea, &raiseErr);
        if (!hasWebArea || !isSafariFrontmost(safariPid)) {
            (void)restoreAndUnlock(NO);
            return [CmdResult fail:raiseErr ?: @"Target Safari window is not focused/frontmost; aborting drag." code:2];
        }
        if (expectedWid == 0) {
            (void)restoreAndUnlock(NO);
            return [CmdResult fail:@"Could not verify target Safari window ID before drag; aborting." code:2];
        }
        {
            __block int refreshedW = 0;
            dispatch_sync(gAEQueue, ^{ refreshedW = aeFindWindowIndexByIdLocked(expectedWid); });
            if (refreshedW != 1) {
                (void)restoreAndUnlock(NO);
                return [CmdResult fail:[NSString stringWithFormat:@"Target Safari window (id=%u) is not frontmost after AXRaise (z-index=%d); aborting drag.", expectedWid, refreshedW] code:2];
            }
            w = refreshedW;
        }
        NSString *pairCall = [NSString stringWithFormat:@"window.__sctl.locatePairForOs(%@, %@, %@)",
            jsonStringLiteral(fromQ), jsonStringLiteral(toQ), isCss ? @"true" : @"false"];
        NSString *prRaw = evalRuntimeOnVerifiedTab(w, t, verifyExpr, pairCall, NO, 10.0, &err, &code);
        if (!prRaw) { (void)restoreAndUnlock(NO); return [CmdResult fail:err code:code]; }
        NSDictionary *pr = jsonParse(prRaw);
        if (![pr isKindOfClass:[NSDictionary class]] || ![pr[@"ok"] boolValue]) {
            (void)restoreAndUnlock(NO);
            return [CmdResult rawErr:jsonEncode(pr ?: @{@"ok": @NO, @"error": @"locatePairForOs failed"}, NO) code:3];
        }
        uint32_t wid = 0; CGRect wb = CGRectZero; NSString *winErr = nil;
        if (!findSafariWindowInfo(safariPid, w, expectedWid, titleHint, YES, &wid, &wb, &winErr)) {
            (void)restoreAndUnlock(NO);
            return [CmdResult fail:winErr ?: @"No matching on-screen Safari window found for drag" code:2];
        }
        CGPoint p1 = CGPointZero, p2 = CGPointZero; NSString *ptErr = nil;
        if (!viewportToScreenPointChecked(wb, hasWebArea, webArea, pr[@"from"], &p1, &ptErr) ||
            !viewportToScreenPointChecked(wb, hasWebArea, webArea, pr[@"to"], &p2, &ptErr)) {
            (void)restoreAndUnlock(NO);
            return [CmdResult fail:ptErr ?: @"Drag endpoints outside Safari viewport" code:3];
        }
        {
            __block int frontW = 0, activeT = 0;
            dispatch_sync(gAEQueue, ^{
                frontW = aeFindWindowIndexByIdLocked(expectedWid);
                if (frontW == 1) activeT = aeGetCurrentTabIndexForWindowLocked(1);
            });
            if (!isSafariFrontmost(safariPid) || frontW != 1 || expectedTab <= 0 || activeT != expectedTab) {
                (void)restoreAndUnlock(NO);
                return [CmdResult fail:@"Target Safari window or active tab changed before drag; aborting." code:2];
            }
        }
        didMoveCursor = YES;
        BOOL dragged = cgDragBetween(p1, p2, steps);
        BOOL focusRestored = restoreAndUnlock(dragged);
        if (!dragged) return [CmdResult fail:@"CGEvent drag failed" code:3];
        NSMutableDictionary *resp = [@{
            @"ok": @YES, @"action": @"drag", @"steps": @(steps),
            @"from": @[@(llround(p1.x)), @(llround(p1.y))],
            @"to": @[@(llround(p2.x)), @(llround(p2.y))],
            @"trusted": @YES,
        } mutableCopy];
        if (!keepFocus && prevFrontPid > 0 && prevFrontPid != safariPid) resp[@"focusRestored"] = @(focusRestored);
        return [CmdResult ok:jsonEncode(resp, YES)];
    }

    if ([cmd isEqualToString:@"type-os"]) {
        NSMutableSet *bools = [NSMutableSet set];
        NSMutableDictionary *vals = [NSMutableDictionary dictionary];
        NSString *argErr = nil;
        NSMutableArray *pos = parseCmdArgs(args, 1, [NSSet setWithArray:@[@"--activate"]], [NSSet setWithArray:@[@"--selector"]], YES, bools, vals, nil, &argErr);
        if (!pos) return [CmdResult fail:argErr code:1];
        if (pos.count < 2) return [CmdResult fail:@"Usage: safari-ctl type-os <target> <text> [--selector @eN|css] [--activate]" code:1];
        if (!AXIsProcessTrusted()) return [CmdResult fail:@"Accessibility permission required for OS keyboard input (AXIsProcessTrusted == false)" code:2];
        NSString *target = pos[0], *text = pos[1], *selector = vals[@"--selector"] ?: @"";
        BOOL keepFocus = [bools containsObject:@"--activate"];
        int w = 1, t = 0, code = 0; NSString *err = nil, *verifyExpr = nil;
        if (!resolveTargetVerified(target, &w, &t, &verifyExpr, nil, &err, &code)) return [CmdResult fail:err code:code];

        NSString *lockErr = nil;
        int lockFd = acquireOsInputLock(&lockErr);
        if (lockFd < 0) return [CmdResult fail:lockErr ?: @"OS input lock failed" code:2];

        pid_t safariPid = currentSafariPidSync();
        pid_t prevFrontPid = !keepFocus ? frontmostAppPid() : 0;
        __block BOOL didActivate = NO;
        BOOL (^restoreAndUnlock)(BOOL) = ^BOOL(BOOL settled) {
            BOOL restored = NO;
            if (!keepFocus) {
                restored = restoreOsFocusAndCursor(prevFrontPid, safariPid, NO, CGPointZero, settled, didActivate);
            }
            releaseOsInputLock(lockFd);
            return restored;
        };

        __block BOOL focusOk = NO;
        __block NSString *titleHint = @"", *focusErr = nil;
        __block uint32_t expectedWid = 0;
        __block int expectedTab = t;
        dispatch_sync(gAEQueue, ^{
            focusOk = aeFocusTabLocked(w, t, &focusErr);
            if (focusOk) {
                didActivate = YES;
                titleHint = aeGetTabPropLocked(w, t, 'pnam');
                expectedWid = aeGetWindowIdLocked(w);
                if (expectedTab <= 0) expectedTab = aeGetCurrentTabIndexForWindowLocked(w);
            }
        });
        if (!focusOk) {
            (void)restoreAndUnlock(NO);
            return [CmdResult fail:focusErr ?: @"Failed to focus Safari for type-os" code:2];
        }
        NSString *raiseErr = nil;
        if (!raiseSafariWindowAndReadWebArea(safariPid, w, titleHint, YES, YES, NULL, &raiseErr) || !isSafariFrontmost(safariPid)) {
            (void)restoreAndUnlock(NO);
            return [CmdResult fail:raiseErr ?: @"Target Safari window is not focused/frontmost; aborting type-os." code:2];
        }
        if (expectedWid == 0) {
            (void)restoreAndUnlock(NO);
            return [CmdResult fail:@"Could not verify target Safari window ID before type-os; aborting." code:2];
        }
        {
            __block int refreshedW = 0;
            dispatch_sync(gAEQueue, ^{ refreshedW = aeFindWindowIndexByIdLocked(expectedWid); });
            if (refreshedW != 1) {
                (void)restoreAndUnlock(NO);
                return [CmdResult fail:[NSString stringWithFormat:@"Target Safari window (id=%u) is not frontmost after AXRaise (z-index=%d); aborting type-os.", expectedWid, refreshedW] code:2];
            }
            w = refreshedW;
        }
        if (selector.length > 0) {
            BOOL isCss = ![selector hasPrefix:@"@e"];
            NSString *call = [NSString stringWithFormat:@"window.__sctl.locateForOs(%@, %@, false, {\"focus\":true})",
                jsonStringLiteral(selector), isCss ? @"true" : @"false"];
            NSString *raw = evalRuntimeOnVerifiedTab(w, t, verifyExpr, call, NO, 10.0, &err, &code);
            if (!raw) { (void)restoreAndUnlock(NO); return [CmdResult fail:err code:code]; }
            NSDictionary *vr = jsonParse(raw);
            if (![vr isKindOfClass:[NSDictionary class]] || ![vr[@"ok"] boolValue]) {
                (void)restoreAndUnlock(NO);
                return [CmdResult rawErr:jsonEncode(vr ?: @{@"ok": @NO, @"error": @"locateForOs failed"}, NO) code:3];
            }
            if (![vr[@"focused"] boolValue]) {
                (void)restoreAndUnlock(NO);
                return [CmdResult fail:@"Target element did not accept DOM focus; aborting type-os." code:3];
            }
        } else if (verifyExpr.length > 0) {
            // H3: Even without --selector, verify tab identity UNDER the OS input lock immediately before typing!
            NSString *missTok = uniqueSentinel(@"TAB_MISS");
            NSString *vjs = wrapVerifiedRawJS(verifyExpr, missTok, @"'ok'");
            NSString *chk = aeRunJSOnTabSync(w, t, vjs, NO, 5.0, &err, &code);
            if (!chk || [chk isEqualToString:missTok]) {
                invalidateTabCache();
                (void)restoreAndUnlock(NO);
                return [CmdResult fail:(!chk && err) ? err : @"Tab identity changed before type-os; aborting." code:2];
            }
        }
        {
            __block int frontW = 0, activeT = 0;
            dispatch_sync(gAEQueue, ^{
                frontW = aeFindWindowIndexByIdLocked(expectedWid);
                if (frontW == 1) activeT = aeGetCurrentTabIndexForWindowLocked(1);
            });
            if (!isSafariFrontmost(safariPid) || frontW != 1 || expectedTab <= 0 || activeT != expectedTab) {
                (void)restoreAndUnlock(NO);
                return [CmdResult fail:@"Target Safari window or active tab changed before type-os; aborting." code:2];
            }
        }
        BOOL typed = cgTypeUnicode(text);
        BOOL focusRestored = restoreAndUnlock(typed);
        if (!typed) return [CmdResult fail:@"CGEvent keyboard posting failed" code:3];
        NSMutableDictionary *resp = [@{@"ok": @YES, @"action": @"type-os", @"length": @(text.length), @"trusted": @YES} mutableCopy];
        if (!keepFocus && prevFrontPid > 0 && prevFrontPid != safariPid) resp[@"focusRestored"] = @(focusRestored);
        return [CmdResult ok:jsonEncode(resp, YES)];
    }

    if ([cmd isEqualToString:@"screenshot"]) {
        NSMutableSet *bools = [NSMutableSet set];
        NSMutableDictionary *vals = [NSMutableDictionary dictionary];
        NSString *argErr = nil;
        NSMutableArray *pos = parseCmdArgs(args, 1,
            [NSSet setWithArray:@[@"--no-activate", @"--activate", @"--full-page"]],
            [NSSet setWithArray:@[@"--max-pages"]], YES, bools, vals, nil, &argErr);
        if (!pos) return [CmdResult fail:argErr code:1];
        if (pos.count < 2) return [CmdResult fail:@"Usage: safari-ctl screenshot <target> <out.png> [--full-page] [--max-pages 12] [--activate]" code:1];
        if ([bools containsObject:@"--activate"] && [bools containsObject:@"--no-activate"]) {
            return [CmdResult fail:@"Cannot combine --activate and --no-activate" code:1];
        }
        BOOL activate = [bools containsObject:@"--activate"];
        BOOL fullPage = [bools containsObject:@"--full-page"];
        int maxPages = vals[@"--max-pages"] ? [vals[@"--max-pages"] intValue] : 12;
        NSString *target = pos[0];
        NSString *outPath = resolveFilePath(pos[1], cwd);
        // Serialize screenshot with close, OS input, and tab-switching BEFORE resolving target indexes.
        NSString *lockErr = nil;
        int shotLockFd = acquireOsInputLock(&lockErr);
        if (shotLockFd < 0) {
            return [CmdResult fail:lockErr ?: @"Failed to acquire OS input lock for screenshot" code:2];
        }
        __block int w = 1;
        int t = 0, code = 0; NSString *err = nil;
        if (!resolveTargetConcrete(target, &w, &t, &err, &code)) {
            releaseOsInputLock(shotLockFd);
            return [CmdResult fail:err code:code];
        }

        pid_t safariPid = currentSafariPidSync();
        __block NSString *titleHint = @"", *tabUrl = @"";
        __block CGRect shotWebArea = CGRectZero;
        __block BOOL hasShotWebArea = NO;
        __block uint32_t wid = 0;
        __block CGRect wb = CGRectZero;
        __block CmdResult *captureResult = nil;

        BOOL (^doCaptureBody)(BOOL, NSString **, int *) = ^BOOL(BOOL painted, NSString **capErrOut, int *capCodeOut) {
            __block uint32_t expectedWid = 0;
            // Pipeline pnam, pURL, and window ID in 1 single 120Hz frame instead of 3 sequential AEs (~16.6ms saved).
            aePipeline(3, 5.0, ^OSStatus(NSUInteger i, pid_t pid, AppleEvent *evt) {
                AEAddressDesc addr;
                AEInitializeDesc(&addr);
                AEInitializeDesc(evt);
                OSStatus err = AECreateDesc(typeKernelProcessID, &pid, sizeof(pid), &addr);
                if (err == noErr) err = AECreateAppleEvent(kAECoreSuite, kAEGetData, &addr, kAutoGenerateReturnID, kAnyTransactionID, evt);
                AEDisposeDesc(&addr);
                if (err != noErr) return err;
                if (i == 2) {
                    AEDesc nullDesc, wDesc, winSpec, idDesc, idSpec;
                    AEInitializeDesc(&nullDesc); AEInitializeDesc(&wDesc); AEInitializeDesc(&winSpec);
                    AEInitializeDesc(&idDesc); AEInitializeDesc(&idSpec);
                    SInt32 wv = w > 0 ? w : 1;
                    DescType pId = 'ID  ';
                    err = AECreateDesc(typeNull, NULL, 0, &nullDesc);
                    if (err == noErr) err = AECreateDesc(typeSInt32, &wv, sizeof(wv), &wDesc);
                    if (err == noErr) err = CreateObjSpecifier(cWindow, &nullDesc, formAbsolutePosition, &wDesc, false, &winSpec);
                    if (err == noErr) err = AECreateDesc(typeType, &pId, sizeof(pId), &idDesc);
                    if (err == noErr) err = CreateObjSpecifier(typeProperty, &winSpec, formPropertyID, &idDesc, false, &idSpec);
                    if (err == noErr) err = AEPutParamDesc(evt, keyDirectObject, &idSpec);
                    AEDisposeDesc(&nullDesc); AEDisposeDesc(&wDesc); AEDisposeDesc(&winSpec);
                    AEDisposeDesc(&idDesc); AEDisposeDesc(&idSpec);
                } else {
                    AEDesc tabSpec, propDesc, propSpec;
                    AEInitializeDesc(&tabSpec); AEInitializeDesc(&propDesc); AEInitializeDesc(&propSpec);
                    DescType propCode = (i == 0) ? 'pnam' : 'pURL';
                    err = makeTabSpecifier(w, t, &tabSpec);
                    if (err == noErr) err = AECreateDesc(typeType, &propCode, sizeof(propCode), &propDesc);
                    if (err == noErr) err = CreateObjSpecifier(typeProperty, &tabSpec, formPropertyID, &propDesc, false, &propSpec);
                    if (err == noErr) err = AEPutParamDesc(evt, keyDirectObject, &propSpec);
                    AEDisposeDesc(&tabSpec); AEDisposeDesc(&propDesc); AEDisposeDesc(&propSpec);
                }
                if (err != noErr) AEDisposeDesc(evt);
                return err;
            }, ^(NSUInteger i, const AppleEvent *reply, OSStatus err) {
                if (err != noErr) return;
                if (i == 2) {
                    SInt32 widVal = 0;
                    if (AEGetParamPtr(reply, keyDirectObject, typeSInt32, NULL, &widVal, sizeof(widVal), NULL) == noErr && widVal > 0) {
                        expectedWid = (uint32_t)widVal;
                    }
                } else if (i == 0) {
                    titleHint = parseTextReply(reply);
                } else {
                    tabUrl = parseTextReply(reply);
                }
            });
            if (activate) {
                hasShotWebArea = raiseSafariWindowAndReadWebArea(safariPid, w, titleHint, NO, YES, fullPage ? &shotWebArea : NULL, nil);
                if (expectedWid > 0) {
                    __block int refreshedW = 0;
                    dispatch_sync(gAEQueue, ^{ refreshedW = aeFindWindowIndexByIdLocked(expectedWid); });
                    if (refreshedW <= 0) {
                        if (capErrOut) *capErrOut = [NSString stringWithFormat:@"Target Safari window (id=%u) could not be re-located after AXRaise; aborting screenshot.", expectedWid];
                        if (capCodeOut) *capCodeOut = 2;
                        return NO;
                    }
                    w = refreshedW;
                }
                usleep(60000);
            } else if (fullPage && AXIsProcessTrusted()) {
                hasShotWebArea = raiseSafariWindowAndReadWebArea(safariPid, w, titleHint, NO, NO, &shotWebArea, nil);
            }
            BOOL hasScreenCap = CGPreflightScreenCaptureAccess();
            NSString *winErr = nil;
            if (!findSafariWindowInfo(safariPid, w, expectedWid, titleHint, titleHint.length > 0 && hasScreenCap, &wid, &wb, &winErr)) {
                NSString *msg = winErr ?: @"No on-screen Safari window found for screenshot";
                if (!activate && safariPid > 0 && [msg containsString:@"No on-screen Safari window found"]) {
                    msg = [msg stringByAppendingString:@" Pass --activate to bring Safari forward."];
                }
                if (capErrOut) *capErrOut = msg;
                if (capCodeOut) *capCodeOut = 2;
                return NO;
            }
            if (!hasScreenCap) {
                captureResult = [CmdResult rawErr:jsonEncode(@{
                    @"ok": @NO,
                    @"reason": @"SCREEN_CAPTURE_DENIED",
                    @"windowId": @(wid),
                    @"error": @"Screen Recording permission required for safari-ctl screenshot (enable in System Settings -> Privacy & Security -> Screen & System Audio Recording)"
                }, NO) code:5];
                return YES;
            }
            [[NSFileManager defaultManager] createDirectoryAtPath:[outPath stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];

            if (!fullPage) {
                NSString *capErr = nil;
                if (!captureWindowPng(wid, outPath, &capErr)) {
                    if (capErrOut) *capErrOut = capErr ?: @"screencapture failed";
                    if (capCodeOut) *capCodeOut = 3;
                    return NO;
                }
                NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:outPath error:nil];
                NSMutableDictionary *resp = [@{
                    @"ok": @YES, @"path": outPath, @"windowId": @(wid),
                    @"bytes": attrs[NSFileSize] ?: @0, @"title": titleHint, @"url": tabUrl, @"fullPage": @NO,
                } mutableCopy];
                if (!activate) resp[@"painted"] = @(painted);
                int pw = 0, ph = 0;
                if (readPngDimensions(outPath, &pw, &ph)) { resp[@"width"] = @(pw); resp[@"height"] = @(ph); }
                captureResult = [CmdResult ok:jsonEncode(resp, YES)];
                return YES;
            }

            // Full-page scroll capture & per-tile zoom-aware CoreGraphics stitch (M8 + M13)
            NSString *sErr = nil; int sCode = 0;
            NSString *siRaw = evalRuntimeOnConcreteTab(w, t, @"window.__sctl.scrollInfo()", NO, 10.0, &sErr, &sCode);
            if (!siRaw) { if (capErrOut) *capErrOut = sErr; if (capCodeOut) *capCodeOut = sCode; return NO; }
            NSDictionary *si = jsonParse(siRaw);
            if (![si isKindOfClass:[NSDictionary class]]) { if (capErrOut) *capErrOut = @"Invalid scrollInfo JSON"; if (capCodeOut) *capCodeOut = 3; return NO; }
            int origY = [si[@"scrollY"] intValue];
            int maxY = [si[@"maxScrollY"] intValue];
            int innerH = MAX(100, [si[@"innerH"] intValue]);
            int innerW = MAX(100, [si[@"innerW"] intValue]);

            char tmpTmpl[PATH_MAX];
            snprintf(tmpTmpl, sizeof(tmpTmpl), "/tmp/sctl-fp-%u-XXXXXX", (unsigned)getuid());
            if (!mkdtemp(tmpTmpl)) { if (capErrOut) *capErrOut = @"Failed to create private temp dir for full-page stitch"; if (capCodeOut) *capCodeOut = 3; return NO; }
            chmod(tmpTmpl, 0700);
            NSString *tmpDir = [NSString stringWithUTF8String:tmpTmpl];

            NSMutableArray<NSString *> *tiles = [NSMutableArray array];
            NSMutableArray<NSNumber *> *deltasCss = [NSMutableArray array];
            int capPages = MAX(1, MIN(24, maxPages));
            int prevY = -1;
            BOOL truncated = NO;
            NSString *capErr = nil;
            int capErrCode = 3;
            for (int page = 0; page < capPages; page++) {
                int targetY = MIN(maxY, page * innerH);
                NSString *yErr = nil; int yCode = 0;
                NSString *yStr = aeRunJSOnTabSync(w, t, [NSString stringWithFormat:@"window.scrollTo({top:%d,behavior:'instant'});String(Math.round(window.scrollY))", targetY], NO, 10.0, &yErr, &yCode);
                if (!yStr) { capErr = yErr ?: @"Scroll failed during full-page screenshot"; capErrCode = (yCode > 0 ? yCode : 2); break; }
                int actualY = [yStr intValue];
                if (page > 0 && actualY <= prevY) {
                    if (actualY < maxY - 2) truncated = YES;
                    break;
                }
                if (!activate) {
                    NSString *tilePErr = nil; int tilePCode = 0;
                    int tilePaint = waitForTabPaint(w, t, YES, 0.5, &tilePErr, &tilePCode);
                    if (tilePaint != 1) {
                        capErr = tilePaint < 0
                            ? (tilePErr ?: @"Failed to verify tile paint during full-page screenshot")
                            : @"Background Safari tab stopped painting during full-page screenshot (window became occluded or hidden). Pass --activate to bring Safari forward.";
                        capErrCode = (tilePaint == 0) ? 2 : (tilePCode > 0 ? tilePCode : 2);
                        break;
                    }
                } else {
                    usleep(90000);
                }
                NSString *tile = [tmpDir stringByAppendingPathComponent:[NSString stringWithFormat:@"tile-%d.png", page]];
                if (!captureWindowPng(wid, tile, &capErr)) { capErrCode = 3; break; }
                [tiles addObject:tile];
                [deltasCss addObject:@(prevY >= 0 ? (actualY - prevY) : 0)];
                prevY = actualY;
                if (actualY >= maxY - 1) break;
                if (page == capPages - 1 && actualY < maxY - 1) truncated = YES;
            }
            NSString *restoredStr = aeRunJSOnTabSync(w, t, [NSString stringWithFormat:@"window.scrollTo({top:%d,behavior:'instant'});String(Math.round(window.scrollY))", origY], NO, 10.0, nil, nil);
            BOOL scrollRestored = (restoredStr != nil && abs([restoredStr intValue] - origY) <= 2);

            double backingScale = MAX(1.0, [si[@"dpr"] doubleValue]);
            if (tiles.count > 0) {
                int t0w = 0, t0h = 0;
                if (readPngDimensions(tiles[0], &t0w, &t0h) && wb.size.width > 10) {
                    double measured = (double)t0w / wb.size.width;
                    if (measured >= 0.5 && measured <= 4.0) backingScale = measured;
                }
            }
            double zoomFactor = 1.0;
            BOOL validShotWebArea = NO;
            if (hasShotWebArea && shotWebArea.size.width > 50 && shotWebArea.size.height > 50) {
                double z = shotWebArea.size.height / (double)innerH;
                double zw = shotWebArea.size.width / (double)innerW;
                double maxZ = MAX(z, zw);
                if (z >= 0.25 && z <= 4.0 && zw >= 0.25 && zw <= 4.0 && fabs(z - zw) <= 0.15 * maxZ) {
                    zoomFactor = z;
                    validShotWebArea = YES;
                }
            }
            double cssToPngScale = backingScale * zoomFactor;
            int chromePx = validShotWebArea
                ? (int)llround(MAX(0.0, shotWebArea.origin.y - wb.origin.y) * backingScale)
                : (int)llround(MAX(0.0, wb.size.height - innerH * zoomFactor) * backingScale);
            int bottomCropPx = validShotWebArea
                ? (int)llround(MAX(0.0, (wb.origin.y + wb.size.height) - (shotWebArea.origin.y + shotWebArea.size.height)) * backingScale)
                : 0;
            NSMutableArray<NSNumber *> *deltasPx = [NSMutableArray arrayWithCapacity:deltasCss.count];
            for (NSNumber *d in deltasCss) [deltasPx addObject:@((int)llround(d.doubleValue * cssToPngScale))];

            int outW = 0, outH = 0;
            NSString *stitchErr = nil;
            BOOL stitched = (capErr == nil) && stitchTilesVertical(tiles, chromePx, bottomCropPx, deltasPx, outPath, &outW, &outH, &stitchErr);
            [[NSFileManager defaultManager] removeItemAtPath:tmpDir error:nil];
            if (!stitched) {
                if (capErrOut) *capErrOut = capErr ?: stitchErr ?: @"Failed to stitch full-page PNG";
                if (capCodeOut) *capCodeOut = capErr ? capErrCode : 3;
                return NO;
            }
            NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:outPath error:nil];
            NSDictionary *resp = @{
                @"ok": @YES, @"path": outPath, @"windowId": @(wid), @"fullPage": @YES,
                @"tiles": @(tiles.count), @"truncated": @(truncated), @"scrollRestored": @(scrollRestored),
                @"width": @(outW), @"height": @(outH),
                @"bytes": attrs[NSFileSize] ?: @0, @"title": titleHint, @"url": tabUrl,
            };
            captureResult = [CmdResult ok:jsonEncode(resp, YES)];
            return YES;
        };

        if (activate) {
            __block BOOL focusOk = NO; __block NSString *focusErr = nil;
            dispatch_sync(gAEQueue, ^{ focusOk = aeFocusTabLocked(w, t, &focusErr); });
            if (!focusOk) {
                releaseOsInputLock(shotLockFd);
                return [CmdResult fail:focusErr ?: @"Failed to focus Safari for screenshot" code:2];
            }
            NSString *capErr = nil; int capCode = 0;
            BOOL ok = doCaptureBody(YES, &capErr, &capCode);
            releaseOsInputLock(shotLockFd);
            if (!ok) return [CmdResult fail:capErr ?: @"Screenshot failed" code:capCode > 0 ? capCode : 3];
            return captureResult;
        }

        NSString *txErr = nil; int txCode = 0;
        BOOL txOk = bgScreenshotTabTransaction(
            t, fullPage,
            ^int{
                __block int cur = -1;
                dispatch_sync(gAEQueue, ^{ cur = aeGetCurrentTabIndexForWindowLocked(w); });
                return cur;
            },
            ^BOOL(int tabIdx, NSString **sErrOut) {
                __block BOOL ok = NO; __block NSString *sErr = nil;
                dispatch_sync(gAEQueue, ^{ ok = aeSelectTabLocked(w, tabIdx, &sErr); });
                if (!ok && sErrOut) *sErrOut = sErr;
                return ok;
            },
            ^int(BOOL switchedTab, NSString **pErrOut, int *pCodeOut) {
                return waitForTabPaint(w, t, switchedTab || fullPage, 0.5, pErrOut, pCodeOut);
            },
            doCaptureBody,
            &txErr, &txCode
        );
        releaseOsInputLock(shotLockFd);
        if (!txOk) return [CmdResult fail:txErr ?: @"Background screenshot failed" code:txCode > 0 ? txCode : 3];
        return captureResult;
    }

    return [CmdResult fail:[NSString stringWithFormat:@"Unknown command: %@\n%@", cmd, usageText()] code:1];
}

// MARK: - Binary Socket Protocol Server

static int writeAllFD(int fd, const void *buf, size_t len) {
    const uint8_t *p = buf;
    while (len > 0) {
        ssize_t n = write(fd, p, len);
        if (n > 0) { p += n; len -= (size_t)n; }
        else if (n < 0 && errno == EINTR) continue;
        else return -1;
    }
    return 0;
}

static int readAllFD(int fd, void *buf, size_t len) {
    uint8_t *p = buf;
    while (len > 0) {
        ssize_t n = read(fd, p, len);
        if (n > 0) { p += n; len -= (size_t)n; }
        else if (n < 0 && errno == EINTR) continue;
        else return -1;
    }
    return 0;
}

static BOOL readU32(const uint8_t *buf, size_t len, size_t *off, uint32_t *out) {
    if (*off + 4 > len) return NO;
    uint32_t be;
    memcpy(&be, buf + *off, 4);
    *off += 4;
    *out = ntohl(be);
    return YES;
}

// H4: Reject invalid UTF-8 by returning nil (never silently coerce to "")
static NSString *readStr(const uint8_t *buf, size_t len, size_t *off) {
    uint32_t slen = 0;
    if (!readU32(buf, len, off, &slen)) return nil;
    if (slen > len || *off > len - slen) return nil;
    if (slen == 0) return @"";
    NSString *s = [[NSString alloc] initWithBytes:buf + *off length:slen encoding:NSUTF8StringEncoding];
    *off += slen;
    return s;
}

static BOOL sendReply(int fd, uint32_t status, int32_t exitCode, NSString *sout, NSString *serr) {
    NSData *od = [sout ?: @"" dataUsingEncoding:NSUTF8StringEncoding];
    NSData *ed = [serr ?: @"" dataUsingEncoding:NSUTF8StringEncoding];
    if (od.length > MAX_FRAME_BYTES || ed.length > MAX_FRAME_BYTES) {
        NSData *errD = [@"{\"ok\":false,\"error\":\"Reply exceeds 32 MiB frame limit\"}\n" dataUsingEncoding:NSUTF8StringEncoding];
        uint32_t hdr[4] = { htonl(REPLY_OK), htonl(2), htonl(0), htonl((uint32_t)errD.length) };
        if (writeAllFD(fd, hdr, sizeof(hdr)) != 0) return NO;
        return writeAllFD(fd, errD.bytes, errD.length) == 0;
    }
    uint32_t hdr[4] = {
        htonl(status),
        htonl((uint32_t)exitCode),
        htonl((uint32_t)od.length),
        htonl((uint32_t)ed.length),
    };
    if (writeAllFD(fd, hdr, sizeof(hdr)) != 0) return NO;
    if (od.length > 0 && writeAllFD(fd, od.bytes, od.length) != 0) return NO;
    if (ed.length > 0 && writeAllFD(fd, ed.bytes, ed.length) != 0) return NO;
    return YES;
}

static void handleClient(int fd) {
    // Persistent keep-alive framing loop: supports 1-shot C clients (EOF immediately after reply)
    // and persistent Python/agent Unix-socket clients (0-spawn reuse across many calls).
    BOOL firstFrame = YES;
    while (1) {
        double idleLimit = firstFrame ? 15.0 : 60.0;
        double waitStart = nowMono();
        BOOL ready = NO;
        while (nowMono() - waitStart < idleLimit) {
            [gStateLock lock];
            BOOL exiting = gShouldExit;
            [gStateLock unlock];
            if (exiting) return;
            struct pollfd pfd = { .fd = fd, .events = POLLIN, .revents = 0 };
            int pr = poll(&pfd, 1, 200);
            if (pr > 0) {
                if (pfd.revents & (POLLERR | POLLNVAL)) return;
                if (pfd.revents & (POLLIN | POLLHUP)) { ready = YES; break; }
            } else if (pr < 0 && errno != EINTR) {
                return;
            }
        }
        if (!ready) return;
        firstFrame = NO;

        BOOL keepGoing = NO;
        @autoreleasepool {
            uint32_t netLen = 0;
            if (readAllFD(fd, &netLen, 4) != 0) return;
            uint32_t frameLen = ntohl(netLen);
            if (frameLen == 0 || frameLen > MAX_FRAME_BYTES) return;
            uint8_t *buf = malloc(frameLen);
            if (!buf) return;
            if (readAllFD(fd, buf, frameLen) != 0) { free(buf); return; }

            size_t off = 0;
            NSString *version = readStr(buf, frameLen, &off);
            NSString *cwd = readStr(buf, frameLen, &off);
            NSString *stdinData = readStr(buf, frameLen, &off);
            uint32_t argc = 0;
            BOOL parseOk = (version != nil && cwd != nil && stdinData != nil && readU32(buf, frameLen, &off, &argc) && argc < 10000);
            NSMutableArray<NSString *> *args = [NSMutableArray arrayWithCapacity:parseOk ? argc : 0];
            for (uint32_t i = 0; parseOk && i < argc; i++) {
                NSString *a = readStr(buf, frameLen, &off);
                if (!a) { parseOk = NO; break; }
                [args addObject:a];
            }
            free(buf);
            if (!parseOk || off != frameLen) return;

            BOOL isDaemonCtl = (args.count >= 1 && [args[0] isEqualToString:@"daemon"]);
            if (!isDaemonCtl && version.length > 0 && ![version isEqualToString:gVersionStamp]) {
                (void)sendReply(fd, REPLY_STALE, 0, @"", @"");
                return;
            }

            [gStateLock lock];
            if (gShouldExit && !isDaemonCtl) {
                [gStateLock unlock];
                // C11: Reply REPLY_STALE (nothing executed) so both C and Python clients transparently reconnect/restart.
                (void)sendReply(fd, REPLY_STALE, 0, @"", @"");
                return;
            }
            gInFlight++;
            gLastActivity = nowMono();
            [gStateLock unlock];

            CmdResult *res = dispatchCommand(args, cwd, stdinData, YES);
            atomic_fetch_add(&gRequests, 1);
            BOOL sent = sendReply(fd, REPLY_OK, res.exitCode, res.stdoutStr, res.stderrStr);

            [gStateLock lock];
            gInFlight--;
            gLastActivity = nowMono();
            [gStateLock unlock];

            if (!sent) return;
            if (isDaemonCtl && args.count >= 2 && ([args[1] isEqualToString:@"stop"] || [args[1] isEqualToString:@"restart"])) {
                return;
            }
            keepGoing = YES;
        }
        if (!keepGoing) return;
    }
}

static int runDaemon(void) {
    const char *envDir = getenv("SAFARI_CTL_SOCK_DIR");
    NSString *rtDir = (envDir && *envDir)
        ? [NSString stringWithUTF8String:envDir]
        : [NSString stringWithFormat:@"/tmp/safari-ctl-%u", (unsigned)getuid()];
    int dirFd = openVerifiedPrivateDir(rtDir);
    if (dirFd < 0) return 1;

    gSocketPath = [rtDir stringByAppendingPathComponent:@"bridge.sock"];
    int lockFd = openat(dirFd, "daemon.lock", O_CREAT | O_RDWR | O_NOFOLLOW, 0600);
    if (lockFd < 0) { close(dirFd); return 1; }
    struct stat lst;
    if (fstat(lockFd, &lst) != 0 || lst.st_uid != getuid()) {
        close(lockFd); close(dirFd); return 1;
    }
    BOOL gotLock = NO;
    for (int i = 0; i < 1300; i++) { // up to 13.0s while an exiting daemon drains an OS action; exits immediately if a live daemon accepts on bridge.sock!
        if (flock(lockFd, LOCK_EX | LOCK_NB) == 0) { gotLock = YES; break; }
        if (errno != EWOULDBLOCK && errno != EAGAIN) break;
        int pfd = socket(AF_UNIX, SOCK_STREAM, 0);
        if (pfd >= 0) {
            struct sockaddr_un pa;
            memset(&pa, 0, sizeof(pa));
            pa.sun_family = AF_UNIX;
            if (strlen(gSocketPath.UTF8String) < sizeof(pa.sun_path)) {
                strncpy(pa.sun_path, gSocketPath.UTF8String, sizeof(pa.sun_path) - 1);
                int cr = connect(pfd, (struct sockaddr *)&pa, sizeof(pa));
                close(pfd);
                if (cr == 0) { close(lockFd); close(dirFd); return 0; }
            } else {
                close(pfd);
            }
        }
        usleep(10000);
    }
    if (!gotLock) {
        close(lockFd); close(dirFd); return 0;
    }

    (void)unlinkat(dirFd, "bridge.sock", 0);
    int serverFd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (serverFd < 0) { close(lockFd); close(dirFd); return 1; }

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    if (strlen(gSocketPath.UTF8String) >= sizeof(addr.sun_path)) {
        close(serverFd); close(lockFd); close(dirFd); return 1;
    }
    strncpy(addr.sun_path, gSocketPath.UTF8String, sizeof(addr.sun_path) - 1);
    if (bind(serverFd, (struct sockaddr *)&addr, sizeof(addr)) != 0 || listen(serverFd, 64) != 0) {
        (void)unlinkat(dirFd, "bridge.sock", 0);
        close(serverFd); close(lockFd); close(dirFd);
        return 1;
    }
    chmod(gSocketPath.UTF8String, 0600);

    if (pipe(gStopPipe) == 0) {
        (void)fcntl(gStopPipe[0], F_SETFL, O_NONBLOCK);
        (void)fcntl(gStopPipe[1], F_SETFL, O_NONBLOCK);
    }

    dispatch_source_t watchdog = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    dispatch_source_set_timer(watchdog, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC), 30 * NSEC_PER_SEC, 5 * NSEC_PER_SEC);
    dispatch_source_set_event_handler(watchdog, ^{
        [gStateLock lock];
        double idle = nowMono() - gLastActivity;
        long active = gInFlight;
        [gStateLock unlock];
        if (active == 0 && idle >= IDLE_TIMEOUT_SEC) {
            signalDaemonStop();
        }
    });
    dispatch_resume(watchdog);

    dispatch_async(gAEQueue, ^{ (void)lookupSafariPidLocked(); });

    dispatch_semaphore_t clientSem = dispatch_semaphore_create(64);
    uid_t myUid = getuid();
    while (1) {
        [gStateLock lock];
        BOOL done = gShouldExit;
        [gStateLock unlock];
        if (done) break;

        struct pollfd pfds[2] = {
            { .fd = serverFd, .events = POLLIN, .revents = 0 },
            { .fd = gStopPipe[0], .events = POLLIN, .revents = 0 },
        };
        nfds_t nfds = (gStopPipe[0] >= 0) ? 2 : 1;
        int pr = poll(pfds, nfds, 500);
        if (pr <= 0) continue;
        if (nfds == 2 && (pfds[1].revents & POLLIN)) break;
        if (!(pfds[0].revents & POLLIN)) continue;

        int cfd = accept(serverFd, NULL, NULL);
        if (cfd < 0) continue;

        uid_t euid = (uid_t)-1;
        gid_t egid = (gid_t)-1;
        if (getpeereid(cfd, &euid, &egid) != 0 || euid != myUid) {
            close(cfd);
            continue;
        }
        struct timeval tv = { .tv_sec = 15, .tv_usec = 0 };
        (void)setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
        (void)setsockopt(cfd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

        dispatch_semaphore_wait(clientSem, DISPATCH_TIME_FOREVER);
        [gStateLock lock];
        gLastActivity = nowMono();
        [gStateLock unlock];

        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            handleClient(cfd);
            close(cfd);
            dispatch_semaphore_signal(clientSem);
        });
    }

    close(serverFd);
    double drainStart = nowMono();
    while (1) {
        [gStateLock lock];
        long left = gInFlight;
        long osLeft = gActiveOsTx;
        [gStateLock unlock];
        if (left <= 0) break;
        double drainLimit = (osLeft > 0) ? 12.0 : 2.0;
        if (nowMono() - drainStart >= drainLimit) break;
        usleep(5000);
    }
    (void)unlinkat(dirFd, "bridge.sock", 0);
    if (gStopPipe[0] >= 0) close(gStopPipe[0]);
    if (gStopPipe[1] >= 0) close(gStopPipe[1]);
    close(lockFd);
    close(dirFd);
    return 0;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        signal(SIGPIPE, SIG_IGN);
        gAEQueue = dispatch_queue_create("safari-ctld.ae", DISPATCH_QUEUE_SERIAL);
        gStateLock = [NSLock new];
        gTabCache = [NSMutableDictionary dictionary];
        gRuntimeLoadedTabs = [NSMutableSet set];
        gStartedAt = nowMono();
        gLastActivity = gStartedAt;
        gRuntimePath = resolveRuntimeJSPath();
        gRuntimeJS = [NSString stringWithContentsOfFile:gRuntimePath encoding:NSUTF8StringEncoding error:nil] ?: @"";
        gRuntimeBuild = computeRuntimeBuildHash(gRuntimeJS);
        gVersionStamp = computeVersionStamp();

        if (argc >= 2 && strcmp(argv[1], "--daemon") == 0) {
            return runDaemon();
        }

        // Direct oneshot mode (--oneshot or direct invocation)
        int startIdx = (argc >= 2 && strcmp(argv[1], "--oneshot") == 0) ? 2 : 1;
        NSMutableArray<NSString *> *args = [NSMutableArray array];
        for (int i = startIdx; i < argc; i++) {
            [args addObject:[NSString stringWithUTF8String:argv[i]]];
        }
        NSString *stdinData = @"";
        if (args.count >= 2) {
            NSString *c0 = args[0];
            NSSet *valued = nil;
            BOOL allowWinTab = NO;
            NSInteger payloadPos = -1;
            if ([c0 isEqualToString:@"parallel"]) {
                valued = [NSSet setWithArray:@[@"--timeout"]];
                payloadPos = 0;
            } else if ([c0 isEqualToString:@"eval"] || [c0 isEqualToString:@"js"]) {
                valued = [NSSet setWithArray:@[@"--timeout", @"--window", @"--tab"]];
                allowWinTab = YES;
                payloadPos = 1;
            } else if ([c0 isEqualToString:@"batch"]) {
                valued = [NSSet setWithArray:@[@"--timeout", @"--window", @"--tab", @"--settle", @"--wait-until", @"--wait-text", @"--max-text", @"--max", @"--max-refs"]];
                allowWinTab = YES;
                payloadPos = 1;
            }
            if (payloadPos >= 0) {
                BOOL afterDD = NO, hasWinTab = NO;
                NSMutableArray<NSString *> *pos = [NSMutableArray arrayWithCapacity:2];
                for (NSUInteger i = 1; i < args.count; i++) {
                    NSString *a = args[i];
                    if (!afterDD && [a isEqualToString:@"--"]) { afterDD = YES; continue; }
                    if (!afterDD && [valued containsObject:a]) {
                        if (allowWinTab && ([a isEqualToString:@"--window"] || [a isEqualToString:@"--tab"])) hasWinTab = YES;
                        i++;
                        continue;
                    }
                    if (!afterDD && [a hasPrefix:@"-"] && a.length > 1) continue;
                    if (pos.count < 2) [pos addObject:a];
                }
                NSInteger slot = (allowWinTab && hasWinTab) ? 0 : payloadPos;
                BOOL wantsStdin = (slot >= 0 && (NSUInteger)slot < pos.count && [pos[(NSUInteger)slot] isEqualToString:@"-"]);
                if (wantsStdin) {
                    NSData *d = [[NSFileHandle fileHandleWithStandardInput] readDataToEndOfFile];
                    stdinData = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] ?: @"";
                }
            }
        }
        NSString *cwd = [[NSFileManager defaultManager] currentDirectoryPath];
        CmdResult *res = dispatchCommand(args, cwd, stdinData, NO);
        if (res.stderrStr.length > 0) {
            NSData *ed = [res.stderrStr dataUsingEncoding:NSUTF8StringEncoding];
            (void)writeAllFD(STDERR_FILENO, ed.bytes, ed.length);
        }
        if (res.stdoutStr.length > 0) {
            NSData *od = [res.stdoutStr dataUsingEncoding:NSUTF8StringEncoding];
            (void)writeAllFD(STDOUT_FILENO, od.bytes, od.length);
        }
        return (int)res.exitCode;
    }
}
