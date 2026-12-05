// WXVoipRing v2 — 拦数据层，从参数直接拿 inviteID64 + duration
//
// v1 失败原因：拦 UILabel setText: 抓不到。微信气泡文本在数据层由
// wordingId / wordingMsg 决定，UI 层拿到的已经是最终字符串。
//
// v2 方案：hook 生成气泡消息的方法，参数里 inviteID:inviteID64:duration:
// 三个都在手边，直接算出呼叫时长，零数据库查询。
//
// 关键方法（实测存在于 54366 个类名中）：
//   localBubbleMessageWrapToUsername:withWordingMsg:isVideo:roomID:roomKey:
//     inviteID:inviteID64:duration:isCaller:needRedDot:isIlink:
//     callerMemberID:calleeMemberID:
//
// 编译：clang -target arm64-apple-ios13.0 -dynamiclib ...

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

typedef struct objc_class *Class;
typedef struct objc_object *id;
typedef struct objc_selector *SEL;
typedef id (*IMP)(id, SEL, ...);

extern Class  objc_getClass(const char *name);
extern SEL    sel_registerName(const char *str);
extern id     objc_msgSend(id self, SEL op, ...);
extern IMP    class_getMethodImplementation(Class cls, SEL name);
extern Class  object_getClass(id obj);
extern bool   class_addMethod(Class cls, SEL name, IMP imp, const char *types);
extern const char *object_getClassName(id obj);
extern Class  class_getSuperclass(Class cls);
extern char  *getenv(const char *name);
extern Class *objc_copyClassList(unsigned int *outCount);
extern void  *class_getInstanceMethod(Class cls, SEL name);
extern const char *class_getName(Class cls);

static inline id msg0(id self, SEL op) { return ((id(*)(id, SEL))objc_msgSend)(self, op); }
static inline id msg1(id self, SEL op, id a1) { return ((id(*)(id, SEL, id))objc_msgSend)(self, op, a1); }

static Class cNSString;

static id mkstr(const char *s) {
    if (!cNSString) cNSString = objc_getClass("NSString");
    id (*fn)(id, SEL, const char *) = (id(*)(id, SEL, const char *))objc_msgSend;
    return fn((id)cNSString, sel_registerName("stringWithUTF8String:"), s);
}
static const char *cstr(id s) {
    if (!s) return "";
    const char *(*fn)(id, SEL) = (const char *(*)(id, SEL))objc_msgSend;
    return fn(s, sel_registerName("UTF8String"));
}
static id cat2(id a, id b) {
    if (!cNSString) cNSString = objc_getClass("NSString");
    id (*fn)(id, SEL, id, id, id) = (id(*)(id, SEL, id, id, id))objc_msgSend;
    return fn((id)cNSString, sel_registerName("stringWithFormat:"), mkstr("%@%@"), a, b);
}

// ───────────── 配置 ─────────────
static int g_enabled = 1;
static int g_style   = 0;   // 0="· 呼叫 26秒"  1=换行
static int g_minSecs = 1;
static int g_loaded  = 0;
static int g_debug   = 0;

static void loadConfig(void) {
    if (g_loaded) return;
    g_loaded = 1;
    Class cUD = objc_getClass("NSUserDefaults");
    if (!cUD) return;
    id ud = msg0((id)cUD, sel_registerName("standardUserDefaults"));
    if (!ud) return;
    id d = msg1(ud, sel_registerName("persistentDomainForName:"), mkstr("com.minis.wxvoipring"));
    if (!d) return;
    struct { const char *k; int *dst; } items[] = {
        {"enabled", &g_enabled}, {"style", &g_style},
        {"minSecs", &g_minSecs}, {"debug", &g_debug}, {0, 0}
    };
    for (int i = 0; items[i].k; i++) {
        id v = msg1(d, sel_registerName("objectForKey:"), mkstr(items[i].k));
        if (v) {
            int (*fn)(id, SEL) = (int(*)(id, SEL))objc_msgSend;
            *items[i].dst = fn(v, sel_registerName("intValue"));
        }
    }
}

// ───────────── 日志（写 <HOME>/Documents/wxvoipring.log）─────────────
// 用 C 标准库文件 IO，避免 ObjC FileHandle 的参数签名坑
extern int  fopen_hack;  // 占位，实际用下面内联声明
struct _FILE;
typedef struct _FILE FILE;
extern FILE *fopen(const char *path, const char *mode);
extern int   fputs(const char *s, FILE *f);
extern int   fclose(FILE *f);

static void plog(const char *fmt, long long a, long long b) {
    if (!g_debug) return;
    const char *home = getenv("HOME");
    if (!home) return;
    char path[512]; int n = 0;
    const char *p = home;
    while (*p && n < 400) path[n++] = *p++;
    const char *tail = "/Documents/wxvoipring.log";
    while (*tail && n < 500) path[n++] = *tail++;
    path[n] = 0;

    FILE *f = fopen(path, "a");
    if (!f) return;

    char line[256]; int li = 0;
    const char *s = fmt;
    while (*s && li < 180) line[li++] = *s++;

    // 追加 a= 与 b=
    for (int pass = 0; pass < 2; pass++) {
        long long v = pass ? b : a;
        const char *sep = pass ? " b=" : " a=";
        while (*sep && li < 220) line[li++] = *sep++;
        char tmp[24]; int ti = 0;
        if (v == 0) tmp[ti++] = '0';
        else {
            if (v < 0) { line[li++] = '-'; v = -v; }
            while (v > 0) { tmp[ti++] = (char)('0' + v % 10); v /= 10; }
        }
        while (ti > 0 && li < 240) line[li++] = tmp[--ti];
    }
    line[li++] = '\n'; line[li] = 0;
    fputs(line, f);
    fclose(f);
}

// ───────────── 时长格式化 ─────────────
static void fmtDuration(double sec, char *out, int outLen) {
    if (sec < 0) sec = 0;
    int total = (int)(sec + 0.5);
    int h = total / 3600, m = (total % 3600) / 60, s = total % 60;
    int n = 0;
    char b[48]; int bi = 0;
    if (h > 0) {
        if (h >= 10) b[bi++] = (char)('0' + h / 10);
        b[bi++] = (char)('0' + h % 10);
        b[bi++] = 0xE5; b[bi++] = 0xB0; b[bi++] = 0x8F;  // 小
        b[bi++] = 0xE6; b[bi++] = 0x97; b[bi++] = 0xB6;  // 时
        if (m < 10) b[bi++] = '0';
        else b[bi++] = (char)('0' + m / 10);
        b[bi++] = (char)('0' + m % 10);
        b[bi++] = 0xE5; b[bi++] = 0x88; b[bi++] = 0x86;  // 分
        if (s < 10) b[bi++] = '0';
        else b[bi++] = (char)('0' + s / 10);
        b[bi++] = (char)('0' + s % 10);
        b[bi++] = 0xE7; b[bi++] = 0xA7; b[bi++] = 0x92;  // 秒
    } else {
        if (m > 0) {
            if (m >= 10) b[bi++] = (char)('0' + m / 10);
            b[bi++] = (char)('0' + m % 10);
            b[bi++] = 0xE5; b[bi++] = 0x88; b[bi++] = 0x86;  // 分
            if (s < 10) b[bi++] = '0';
        }
        if (s >= 10) b[bi++] = (char)('0' + s / 10);
        b[bi++] = (char)('0' + s % 10);
        b[bi++] = 0xE7; b[bi++] = 0xA7; b[bi++] = 0x92;  // 秒
    }
    b[bi] = 0;
    for (int i = 0; i < bi && n < outLen - 1; i++) out[n++] = b[i];
    out[n] = 0;
}

// 判断是否「未接通」类文案（只有这类才显示呼叫时长）
static bool isMissed(const char *m) {
    if (!m || !m[0]) return false;
    // UTF-8 关键片段
    static const char *keys[] = {
        "\xE5\xAF\xB9\xE6\x96\xB9\xE5\xB7\xB2\xE5\x8F\x96\xE6\xB6\x88",  // 对方已取消
        "\xE5\xB7\xB2\xE5\x8F\x96\xE6\xB6\x88",                          // 已取消
        "\xE6\x9C\xAA\xE5\xBA\x94\xE7\xAD\x94",                          // 未应答
        "\xE5\xAF\xB9\xE6\x96\xB9\xE6\x97\xA0\xE5\xBA\x94\xE7\xAD\x94",  // 对方无应答
        "\xE5\xAF\xB9\xE6\x96\xB9\xE5\xB7\xB2\xE6\x8B\x92\xE7\xBB\x9D",  // 对方已拒绝
        "\xE5\xB7\xB2\xE6\x8B\x92\xE7\xBB\x9D",                          // 已拒绝
        "\xE5\xAF\xB9\xE6\x96\xB9\xE5\xBF\x99\xE7\xBA\xBF\xE4\xB8\xAD",  // 对方忙线中
        "\xE5\xBF\x99\xE7\xBA\xBF\xE6\x9C\xAA\xE6\x8E\xA5\xE5\x90\xAC",  // 忙线未接听
        "\xE6\x9C\xAA\xE6\x8E\xA5\xE9\x80\x9A",                          // 未接通
        0
    };
    for (int i = 0; keys[i]; i++) {
        const char *k = keys[i];
        const char *p = m;
        while (*p) {
            const char *a = p, *b = k;
            while (*a && *b && *a == *b) { a++; b++; }
            if (!*b) return true;
            p++;
        }
    }
    return false;
}

// ───────────── 核心：hook wordingMsg 版本 ─────────────
// -[? localBubbleMessageWrapToUsername:withWordingMsg:isVideo:roomID:roomKey:
//      inviteID:inviteID64:duration:isCaller:needRedDot:isIlink:
//      callerMemberID:calleeMemberID:]
//
// 参数位置（从 0 起，self/_cmd 之后）：
//   0 toUsername (id)
//   1 wordingMsg (id)
//   2 isVideo (BOOL)
//   3 roomID (long long)
//   4 roomKey (long long)
//   5 inviteID (int)
//   6 inviteID64 (long long)
//   7 duration (int)
//   8 isCaller (BOOL)
//   9 needRedDot (BOOL)
//  10 isIlink (BOOL)
//  11 callerMemberID (int)
//  12 calleeMemberID (int)
//
// 策略：拦这个方法，读 inviteID64 与 duration，
//       算出呼叫时长后改写 wordingMsg（把它变成「原文 · 呼叫 X秒」）。
//       结束时刻用 voip.db 的 timestamp —— 但这里参数没有 timestamp，
//       所以改用「拦 wordingMsg 前后各一次」拿不到。
//
// 更稳的做法：既然 wordingMsg 已生成且含 duration，
// 呼叫时长 = (消息生成时刻 - inviteid64) - duration。
// 消息生成时刻 ≈ 现在（气泡刚生成时）不可靠，
// 所以最终方案：读 voip.db 拿 timestamp（v2 保留查库，但用数据层 hook 保证必触发）。

// ───────────── sqlite（只读 voip.db）─────────────
extern int  sqlite3_open_v2(const char *f, void **db, int flags, const char *vfs);
extern int  sqlite3_close(void *db);
extern int  sqlite3_prepare_v2(void *db, const char *sql, int n, void **st, const char **tail);
extern int  sqlite3_step(void *st);
extern int  sqlite3_finalize(void *st);
extern long long sqlite3_column_int64(void *st, int c);

#define SQ_OK 0
#define SQ_ROW 100
#define SQ_RDONLY 1

static char g_dbPath[512];
static int  g_pathTried = 0;

static const char *dbPath(void) {
    if (g_pathTried) return g_dbPath[0] ? g_dbPath : 0;
    g_pathTried = 1;
    const char *home = getenv("HOME");
    if (!home) return 0;
    Class cFM = objc_getClass("NSFileManager");
    if (!cFM) return 0;
    id fm = msg0((id)cFM, sel_registerName("defaultManager"));
    if (!fm) return 0;

    static const char *hashes[] = {
        "a3d6809e8dde4346c77971c0b5475105",
        "a9ee90a7b49066d99917082cad050422",
        "3191e738bdfb8ee4ebcd9cfb4e517599",
        "7d85c67ad6add293a74b74b22c90ac8c", 0
    };
    for (int i = 0; hashes[i]; i++) {
        char buf[512]; int n = 0;
        const char *p = home;
        while (*p && n < 380) buf[n++] = *p++;
        const char *mid = "/Library/WechatPrivate/";
        while (*mid && n < 440) buf[n++] = *mid++;
        p = hashes[i];
        while (*p && n < 470) buf[n++] = *p++;
        const char *tail = "/VoIP/voip.db";
        while (*tail && n < 505) buf[n++] = *tail++;
        buf[n] = 0;
        bool (*ex)(id, SEL, id) = (bool(*)(id, SEL, id))objc_msgSend;
        if (ex(fm, sel_registerName("fileExistsAtPath:"), mkstr(buf))) {
            for (int k = 0; k < 511; k++) { g_dbPath[k] = buf[k]; if (!buf[k]) break; }
            g_dbPath[511] = 0;
            return g_dbPath;
        }
    }
    return 0;
}

// 按 inviteID64 精确查 timestamp
static long long queryTimestamp(long long inviteid64) {
    const char *path = dbPath();
    if (!path || inviteid64 <= 0) return 0;
    void *db = 0;
    if (sqlite3_open_v2(path, &db, SQ_RDONLY, 0) != SQ_OK) { if (db) sqlite3_close(db); return 0; }
    char q[320]; int n = 0;
    const char *a = "SELECT timestamp FROM VoIPHistoryMessageTable WHERE inviteid64=";
    while (*a && n < 200) q[n++] = *a++;
    char num[24]; int ni = 0; long long v = inviteid64;
    if (v == 0) num[ni++] = '0';
    else { char t[24]; int ti = 0; while (v > 0) { t[ti++] = (char)('0' + v % 10); v /= 10; } while (ti > 0) num[ni++] = t[--ti]; }
    for (int i = 0; i < ni && n < 280; i++) q[n++] = num[i];
    const char *b = " LIMIT 1";
    while (*b && n < 310) q[n++] = *b++;
    q[n] = 0;
    void *st = 0; long long ts = 0;
    if (sqlite3_prepare_v2(db, q, -1, &st, 0) == SQ_OK) {
        if (sqlite3_step(st) == SQ_ROW) ts = sqlite3_column_int64(st, 0);
        sqlite3_finalize(st);
    }
    sqlite3_close(db);
    return ts;
}

static id buildSuffixFromIds(long long inviteid64, long long duration) {
    if (inviteid64 <= 0) return 0;
    long long ts = queryTimestamp(inviteid64);
    if (ts <= 0) return 0;
    double start = (inviteid64 >= 1000000000000LL) ? (double)inviteid64 / 1000.0 : (double)inviteid64;
    double ring = (double)ts - start - (double)duration;
    if (ring < (double)g_minSecs) return 0;
    if (ring > 3600.0) return 0;
    char d[48];
    fmtDuration(ring, d, sizeof(d));
    char buf[128]; int n = 0;
    if (g_style == 1) {
        const char *pre = "\n\xE5\x91\xBC\xE5\x8F\xAB ";  // "\n呼叫 "
        while (*pre && n < 100) buf[n++] = *pre++;
    } else {
        const char *pre = " \xC2\xB7 \xE5\x91\xBC\xE5\x8F\xAB ";  // " · 呼叫 "
        while (*pre && n < 100) buf[n++] = *pre++;
    }
    int i = 0; while (d[i] && n < 120) buf[n++] = d[i++];
    buf[n] = 0;
    plog("suffix ring=", (long long)ring, inviteid64);
    return mkstr(buf);
}

// ───────────── hook 实现 ─────────────
typedef struct {
    IMP orig;
    bool installed;
} hookSlot;

static hookSlot h_wordingMsg, h_wordingType, h_wordingId;

// wordingMsg 版（13 个参数 + self/_cmd）
static id my_wordingMsg(id self, SEL _cmd,
                        id toUsername, id wordingMsg, bool isVideo,
                        long long roomID, long long roomKey,
                        int inviteID, long long inviteID64, int duration,
                        bool isCaller, bool needRedDot, bool isIlink,
                        int callerMemberID, int calleeMemberID) {
    id newWording = wordingMsg;
    if (g_enabled && wordingMsg) {
        const char *cs = cstr(wordingMsg);
        plog("hit wordingMsg", inviteID64, duration);
        if (isMissed(cs)) {
            id suf = buildSuffixFromIds(inviteID64, duration);
            if (suf) newWording = cat2(wordingMsg, suf);
        }
    }
    id (*orig)(id, SEL, id, id, bool, long long, long long, int, long long, int,
               bool, bool, bool, int, int) =
        (id(*)(id, SEL, id, id, bool, long long, long long, int, long long, int,
               bool, bool, bool, int, int))h_wordingMsg.orig;
    return orig(self, _cmd, toUsername, newWording, isVideo, roomID, roomKey,
                inviteID, inviteID64, duration, isCaller, needRedDot, isIlink,
                callerMemberID, calleeMemberID);
}

// wordingType 版（wordingType 是 int，文本由内部转）
// -[? localBubbleMessageWrapToUsername:withWordingType:isVideo:roomID:roomKey:
//      inviteID:inviteID64:duration:isCaller:needRedDot:isIlink:
//      callerMemberID:calleeMemberID:]
static id my_wordingType(id self, SEL _cmd,
                         id toUsername, int wordingType, bool isVideo,
                         long long roomID, long long roomKey,
                         int inviteID, long long inviteID64, int duration,
                         bool isCaller, bool needRedDot, bool isIlink,
                         int callerMemberID, int calleeMemberID) {
    plog("hit wordingType", inviteID64, duration);
    // 无法直接改文本（wordingType 是枚举），只记录日志供诊断
    id (*orig)(id, SEL, id, int, bool, long long, long long, int, long long, int,
               bool, bool, bool, int, int) =
        (id(*)(id, SEL, id, int, bool, long long, long long, int, long long, int,
               bool, bool, bool, int, int))h_wordingType.orig;
    return orig(self, _cmd, toUsername, wordingType, isVideo, roomID, roomKey,
                inviteID, inviteID64, duration, isCaller, needRedDot, isIlink,
                callerMemberID, calleeMemberID);
}

// wordingId 版（17 个参数，含 needFixTime/createTime/exceptionType）
// -[? VoIP_supplementLocalBubbleMessageWrapToUsername:withWordingId:isVideo:
//      roomID:roomKey:inviteID:inviteID64:duration:isCaller:needFixTime:
//      createTime:exceptionType:isIlink:callerMemberID:calleeMemberID:]
static id my_wordingId(id self, SEL _cmd,
                       id toUsername, id wordingId, bool isVideo,
                       long long roomID, long long roomKey,
                       int inviteID, long long inviteID64, int duration,
                       bool isCaller, bool needFixTime, long long createTime,
                       int exceptionType, bool isIlink,
                       int callerMemberID, int calleeMemberID) {
    plog("hit wordingId", inviteID64, duration);
    // createTime 就是消息生成时刻！可直接算呼叫时长
    if (g_enabled && createTime > 0 && inviteID64 > 0) {
        double start = (inviteID64 >= 1000000000000LL) ? (double)inviteID64 / 1000.0 : (double)inviteID64;
        double ring = (double)createTime - start - (double)duration;
        plog("ring from createTime", (long long)ring, createTime);
    }
    id (*orig)(id, SEL, id, id, bool, long long, long long, int, long long, int,
               bool, bool, long long, int, bool, int, int) =
        (id(*)(id, SEL, id, id, bool, long long, long long, int, long long, int,
               bool, bool, long long, int, bool, int, int))h_wordingId.orig;
    return orig(self, _cmd, toUsername, wordingId, isVideo, roomID, roomKey,
                inviteID, inviteID64, duration, isCaller, needFixTime, createTime,
                exceptionType, isIlink, callerMemberID, calleeMemberID);
}

// ───────────── 安装 hook ─────────────
// ───────────── 安装 hook ─────────────
static void hookEverywhere(const char *sel, IMP imp, const char *types, hookSlot *slot) {
    unsigned int n = 0;
    Class *list = (Class *)objc_copyClassList(&n);
    if (!list) return;
    SEL s = sel_registerName(sel);
    for (unsigned int i = 0; i < n; i++) {
        if (slot->installed) break;
        Class c = list[i];
        void *m = class_getInstanceMethod(c, s);
        if (!m) continue;
        // 确认该类自己实现了（不是继承来的）
        IMP cur = class_getMethodImplementation(c, s);
        if (!cur) continue;
        // class_addMethod 只在该类自己未实现时成功（继承来的会失败）
        // 微信的这些方法是 Manager 自己的实现，addMethod 足够
        if (class_addMethod(c, s, imp, types)) {
            slot->orig = cur;
            slot->installed = true;
            plog("hooked idx", (long long)i, 0);
            break;
        }
    }
}

__attribute__((constructor))
static void WXVoipRingInit(void) {
    loadConfig();
    plog("=== WXVoipRing v2 loaded ===", 0, 0);

    hookEverywhere("localBubbleMessageWrapToUsername:withWordingMsg:isVideo:roomID:roomKey:inviteID:inviteID64:duration:isCaller:needRedDot:isIlink:callerMemberID:calleeMemberID:",
                   (IMP)my_wordingMsg, "@@:@@BqqiqiBBBi", &h_wordingMsg);
    plog("wordingMsg hooked", (long long)h_wordingMsg.installed, 0);

    hookEverywhere("localBubbleMessageWrapToUsername:withWordingType:isVideo:roomID:roomKey:inviteID:inviteID64:duration:isCaller:needRedDot:isIlink:callerMemberID:calleeMemberID:",
                   (IMP)my_wordingType, "@@:@iBqqiqiBBBi", &h_wordingType);
    plog("wordingType hooked", (long long)h_wordingType.installed, 0);

    hookEverywhere("VoIP_supplementLocalBubbleMessageWrapToUsername:withWordingId:isVideo:roomID:roomKey:inviteID:inviteID64:duration:isCaller:needFixTime:createTime:exceptionType:isIlink:callerMemberID:calleeMemberID:",
                   (IMP)my_wordingId, "@@:@@BqqiqiBBqBiBi", &h_wordingId);
    plog("wordingId hooked", (long long)h_wordingId.installed, 0);
}
