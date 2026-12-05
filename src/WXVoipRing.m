// WXVoipRing — 在微信通话气泡后追加显示「呼叫/响铃时长」
//
// 原理：微信气泡文本「对方已取消」只显示结果，不显示对方打了多久。
// voip.db 的 VoIPHistoryMessageTable 里 inviteid64 存的是对方按下呼叫的
// 毫秒时间戳，与 timestamp 相减即呼叫/响铃持续时长。
// 本插件在气泡渲染时读 voip.db，把时长追加到气泡文本后面。
//
// 编译：clang -target arm64-apple-ios13.0 -fuse-ld=lld -dynamiclib ...

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

// ─────────────────────────────────────────────────────────────
// ObjC runtime 最小声明（零系统头文件依赖）
// ─────────────────────────────────────────────────────────────
typedef struct objc_class *Class;
typedef struct objc_object *id;
typedef struct objc_selector *SEL;
typedef id (*IMP)(id, SEL, ...);

typedef struct {
    Class  isa;
    Class  superclass;
    const char *name;
} objc_class_t;

struct objc_method {
    SEL  name;
    const char *types;
    IMP  imp;
};

// 外部符号（链接时由 libobjc / libSystem 提供）
extern Class  objc_getClass(const char *name);
extern SEL    sel_registerName(const char *str);
extern id objc_msgSend(id self, SEL op, ...);
extern IMP    class_getMethodImplementation(Class cls, SEL name);
extern Class  object_getClass(id obj);
extern bool   class_addMethod(Class cls, SEL name, IMP imp, const char *types);
extern const char *object_getClassName(id obj);
extern Class class_getSuperclass(Class cls);
extern int    sqlite3_open_v2(const char *filename, void **ppDb, int flags, const char *zVfs);
extern int    sqlite3_close(void *db);
extern int    sqlite3_prepare_v2(void *db, const char *sql, int nByte, void **stmt, const char **pzTail);
extern int    sqlite3_step(void *stmt);
extern int    sqlite3_finalize(void *stmt);
extern long long sqlite3_column_int64(void *stmt, int iCol);
extern const unsigned char *sqlite3_column_text(void *stmt, int iCol);
extern int    sqlite3_column_type(void *stmt, int iCol);
extern const char *sqlite3_errmsg(void *db);
extern char *getenv(const char *name);

// libobjc 里 objc_msgSend 的真实函数指针
static inline id msg(id self, SEL op) {
    return ((id (*)(id, SEL))objc_msgSend)(self, op);
}
static inline id msg1(id self, SEL op, id a1) {
    return ((id (*)(id, SEL, id))objc_msgSend)(self, op, a1);
}
static inline id msg2(id self, SEL op, id a1, id a2) {
    return ((id (*)(id, SEL, id, id))objc_msgSend)(self, op, a1, a2);
}
static inline long long msgLL(id self, SEL op) {
    return ((long long (*)(id, SEL))objc_msgSend)(self, op);
}
static inline id msgLLret(id self, SEL op, long long a1) {
    return ((id (*)(id, SEL, long long))objc_msgSend)(self, op, a1);
}

// ─────────────────────────────────────────────────────────────
// Foundation 常用方法（动态查找，避免符号依赖）
// ─────────────────────────────────────────────────────────────
static Class clsNSString, clsNSNumber, clsNSMutableString;

static id mkstr(const char *s) {
    if (!clsNSString) clsNSString = objc_getClass("NSString");
    id (*fn)(id, SEL, const char *) = (id (*)(id, SEL, const char *))objc_msgSend;
    return fn((id)clsNSString, sel_registerName("stringWithUTF8String:"), s);
}
static id mkstrLen(const char *s, unsigned long n) {
    (void)n;
    return mkstr(s);
}
static const char *cstr(id nsstr) {
    if (!nsstr) return "";
    return ((const char *(*)(id, SEL))objc_msgSend)(nsstr, sel_registerName("UTF8String"));
}
static unsigned long slen(id nsstr) {
    if (!nsstr) return 0;
    return ((unsigned long (*)(id, SEL))objc_msgSend)(nsstr, sel_registerName("length"));
}
static bool seq(id a, id b) {
    if (!a || !b) return false;
    return ((bool (*)(id, SEL, id))objc_msgSend)(a, sel_registerName("isEqualToString:"), b);
}
static id cat(id a, id b) {
    if (!clsNSString) clsNSString = objc_getClass("NSString");
    id (*fn)(id, SEL, id, id, id) = (id (*)(id, SEL, id, id, id))objc_msgSend;
    return fn((id)clsNSString, sel_registerName("stringWithFormat:"), mkstr("%@%@"), a, b);
}

// NSNumber longLongValue
static long long numLL(id n) {
    if (!n) return 0;
    return ((long long (*)(id, SEL))objc_msgSend)(n, sel_registerName("longLongValue"));
}

// ─────────────────────────────────────────────────────────────
// 配置（NSUserDefaults 域 com.minis.wxvoipring）
//   enabled  : 总开关（默认 YES）
//   style    : 0=追加在后面「对方已取消 · 呼叫 26s」(默认)
//              1=换行「对方已取消\n呼叫 26s」
//   minSecs  : 小于该秒数不显示（默认 1，避免响一声的噪音）
// ─────────────────────────────────────────────────────────────
static int  g_enabled = 1;
static int  g_style   = 0;
static int  g_minSecs = 1;
static int  g_loaded  = 0;

static void loadConfig(void) {
    if (g_loaded) return;
    g_loaded = 1;
    Class clsUD = objc_getClass("NSUserDefaults");
    if (!clsUD) return;
    id ud = msg((id)clsUD, sel_registerName("standardUserDefaults"));
    if (!ud) return;
    id d = msg1(ud, sel_registerName("persistentDomainForName:"), mkstr("com.minis.wxvoipring"));
    if (!d) return;
    id v;
    v = msg1(d, sel_registerName("objectForKey:"), mkstr("enabled"));
    if (v) g_enabled = ((int (*)(id, SEL))objc_msgSend)(v, sel_registerName("intValue"));
    v = msg1(d, sel_registerName("objectForKey:"), mkstr("style"));
    if (v) g_style = ((int (*)(id, SEL))objc_msgSend)(v, sel_registerName("intValue"));
    v = msg1(d, sel_registerName("objectForKey:"), mkstr("minSecs"));
    if (v) g_minSecs = ((int (*)(id, SEL))objc_msgSend)(v, sel_registerName("intValue"));
}

// ─────────────────────────────────────────────────────────────
// voip.db 查询：按 svrid 或 roomid 取 inviteid64 / timestamp / duration
// ─────────────────────────────────────────────────────────────
#define SQLITE_OK 0
#define SQLITE_ROW 100
#define SQLITE_OPEN_READONLY 0x00000001
#define SQLITE_OPEN_NOFOLLOW 0x01000000

static char g_dbPath[512];
static int  g_pathTried = 0;

// 从微信容器拼出 voip.db 路径：/<AppData>/Library/WechatPrivate/<hash>/VoIP/voip.db
// 用 NSHomeDirectory() 动态拼，兼容任何容器 UUID
static const char *dbPath(void) {
    if (g_pathTried) return g_dbPath[0] ? g_dbPath : 0;
    g_pathTried = 1;

    Class clsNSFileMgr = objc_getClass("NSFileManager");
    if (!clsNSFileMgr) return 0;
    id fm = msg((id)clsNSFileMgr, sel_registerName("defaultManager"));
    id home = msg(fm, sel_registerName("currentDirectoryPath"));
    // 微信用 NSHomeDirectory()，这里直接取环境变量更稳
    const char *h = getenv("HOME");
    if (!h) return 0;

    // 扫 Library/WechatPrivate/*/VoIP/voip.db
    // 用 NSFileManager 列举目录
    id url = ((id (*)(id, SEL, id))objc_msgSend)(
        (id)clsNSFileMgr, sel_registerName("URLForDirectory:inDomain:appropriateForURL:create:error:"),
        0 /*NSLibraryDirectory*/);
    // 上面可能失败，直接手工拼 + 尝试已知 hash
    static const char *hashes[] = {
        "a3d6809e8dde4346c77971c0b5475105",
        "a9ee90a7b49066d99917082cad050422",
        "3191e738bdfb8ee4ebcd9cfb4e517599",
        "7d85c67ad6add293a74b74b22c90ac8c",
        0
    };
    // 先用 NSString 拼路径，用 fileExists 校验
    for (int i = 0; hashes[i]; i++) {
        char buf[512];
        int n = 0;
        const char *p = h;
        while (*p && n < 400) buf[n++] = *p++;
        const char *mid = "/Library/WechatPrivate/";
        while (*mid && n < 460) buf[n++] = *mid++;
        p = hashes[i];
        while (*p && n < 480) buf[n++] = *p++;
        const char *tail = "/VoIP/voip.db";
        while (*tail && n < 510) buf[n++] = *tail++;
        buf[n] = 0;

        id ns = mkstr(buf);
        bool ex = ((bool (*)(id, SEL, id))objc_msgSend)(
            fm, sel_registerName("fileExistsAtPath:"), ns);
        if (ex) {
            for (int k = 0; k < 511 && buf[k]; k++) g_dbPath[k] = buf[k];
            g_dbPath[511] = 0;
            return g_dbPath;
        }
    }
    return 0;
}

typedef struct {
    long long inviteid64;
    long long timestamp;
    long long duration;
    long long roomid;
    long long svrid;
    char      msg[128];
    int       ok;
} voipRow;

static voipRow queryBySvrId(long long svrid) {
    voipRow r; r.ok = 0; r.inviteid64 = 0; r.timestamp = 0; r.duration = 0; r.roomid = 0; r.svrid = 0; r.msg[0] = 0;
    const char *path = dbPath();
    if (!path) return r;
    void *db = 0;
    if (sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, 0) != SQLITE_OK) {
        if (db) sqlite3_close(db);
        return r;
    }
    const char *sql = "SELECT inviteid64,timestamp,duration,roomid,svrid,msg FROM VoIPHistoryMessageTable WHERE svrid=?1 LIMIT 1";
    void *stmt = 0;
    if (sqlite3_prepare_v2(db, sql, -1, &stmt, 0) == SQLITE_OK) {
        // 绑定参数（用 sqlite3_bind_int64 的等价：这里改用拼接 SQL 更简单，避免再声明 bind）
        sqlite3_finalize(stmt);
        stmt = 0;
        char q[512];
        // svrid 是数字，直接拼
        int n = 0;
        const char *a = "SELECT inviteid64,timestamp,duration,roomid,svrid,msg FROM VoIPHistoryMessageTable WHERE svrid=";
        while (*a && n < 400) q[n++] = *a++;
        // 手写 long long 转字符串
        char num[24]; int ni = 0; long long v = svrid;
        if (v == 0) num[ni++] = '0';
        else { char tmp[24]; int ti = 0; while (v > 0) { tmp[ti++] = (char)('0' + (v % 10)); v /= 10; } while (ti > 0) num[ni++] = tmp[--ti]; }
        for (int i = 0; i < ni && n < 500; i++) q[n++] = num[i];
        const char *b = " LIMIT 1";
        while (*b && n < 510) q[n++] = *b++;
        q[n] = 0;

        if (sqlite3_prepare_v2(db, q, -1, &stmt, 0) == SQLITE_OK) {
            if (sqlite3_step(stmt) == SQLITE_ROW) {
                r.inviteid64 = sqlite3_column_int64(stmt, 0);
                r.timestamp  = sqlite3_column_int64(stmt, 1);
                r.duration   = sqlite3_column_int64(stmt, 2);
                r.roomid     = sqlite3_column_int64(stmt, 3);
                r.svrid      = sqlite3_column_int64(stmt, 4);
                const unsigned char *t = sqlite3_column_text(stmt, 5);
                if (t) { int i = 0; while (t[i] && i < 127) { r.msg[i] = (char)t[i]; i++; } r.msg[i] = 0; }
                r.ok = 1;
            }
            sqlite3_finalize(stmt);
        }
    }
    sqlite3_close(db);
    return r;
}

static voipRow queryByRoomId(long long roomid) {
    voipRow r; r.ok = 0; r.inviteid64 = 0; r.timestamp = 0; r.duration = 0; r.roomid = 0; r.svrid = 0; r.msg[0] = 0;
    const char *path = dbPath();
    if (!path) return r;
    void *db = 0;
    if (sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, 0) != SQLITE_OK) {
        if (db) sqlite3_close(db);
        return r;
    }
    char q[512]; int n = 0;
    const char *a = "SELECT inviteid64,timestamp,duration,roomid,svrid,msg FROM VoIPHistoryMessageTable WHERE roomid=";
    while (*a && n < 400) q[n++] = *a++;
    char num[24]; int ni = 0; long long v = roomid;
    if (v == 0) num[ni++] = '0';
    else { char tmp[24]; int ti = 0; while (v > 0) { tmp[ti++] = (char)('0' + (v % 10)); v /= 10; } while (ti > 0) num[ni++] = tmp[--ti]; }
    for (int i = 0; i < ni && n < 480; i++) q[n++] = num[i];
    const char *b = " AND inviteid64>0 ORDER BY timestamp ASC LIMIT 1";
    while (*b && n < 510) q[n++] = *b++;
    q[n] = 0;

    void *stmt = 0;
    if (sqlite3_prepare_v2(db, q, -1, &stmt, 0) == SQLITE_OK) {
        if (sqlite3_step(stmt) == SQLITE_ROW) {
            r.inviteid64 = sqlite3_column_int64(stmt, 0);
            r.timestamp  = sqlite3_column_int64(stmt, 1);
            r.duration   = sqlite3_column_int64(stmt, 2);
            r.roomid     = sqlite3_column_int64(stmt, 3);
            r.svrid      = sqlite3_column_int64(stmt, 4);
            const unsigned char *t = sqlite3_column_text(stmt, 5);
            if (t) { int i = 0; while (t[i] && i < 127) { r.msg[i] = (char)t[i]; i++; } r.msg[i] = 0; }
            r.ok = 1;
        }
        sqlite3_finalize(stmt);
    }
    sqlite3_close(db);
    return r;
}

// ─────────────────────────────────────────────────────────────
// 时长格式化
// ─────────────────────────────────────────────────────────────
static void fmtDuration(double sec, char *out, int outLen) {
    if (sec < 0) sec = 0;
    int total = (int)(sec + 0.5);
    int h = total / 3600, m = (total % 3600) / 60, s = total % 60;
    int n = 0;
    if (h > 0) {
        // "1小时02分03秒"
        char b[32]; int bi = 0;
        if (h >= 10) b[bi++] = (char)('0' + h / 10);
        b[bi++] = (char)('0' + h % 10);
        const char *u = "小时"; while (*u) b[bi++] = *u++;
        if (m < 10) b[bi++] = '0';
        if (m >= 10) b[bi++] = (char)('0' + m / 10);
        if (m >= 10) b[bi++] = (char)('0' + m % 10);
        else b[bi++] = (char)('0' + m);
        const char *u2 = "分"; while (*u2) b[bi++] = *u2++;
        if (s < 10) b[bi++] = '0';
        if (s >= 10) b[bi++] = (char)('0' + s / 10);
        if (s >= 10) b[bi++] = (char)('0' + s % 10);
        else b[bi++] = (char)('0' + s);
        const char *u3 = "秒"; while (*u3) b[bi++] = *u3++;
        b[bi] = 0;
        for (int i = 0; i < bi && n < outLen - 1; i++) out[n++] = b[i];
    } else {
        // "26秒" 或 "1分26秒"
        char b[32]; int bi = 0;
        if (m > 0) {
            if (m >= 10) b[bi++] = (char)('0' + m / 10);
            b[bi++] = (char)('0' + m % 10);
            const char *u = "分"; while (*u) b[bi++] = *u++;
            if (s < 10) b[bi++] = '0';
        }
        if (s >= 10) b[bi++] = (char)('0' + s / 10);
        b[bi++] = (char)('0' + s % 10);
        const char *u = "秒"; while (*u) b[bi++] = *u++;
        b[bi] = 0;
        for (int i = 0; i < bi && n < outLen - 1; i++) out[n++] = b[i];
    }
    out[n] = 0;
}

// 判断该气泡是否属于「未接通」类（需要显示呼叫时长）
static bool isMissedType(const char *m) {
    if (!m || !m[0]) return false;
    const char *keys[] = {"对方已取消", "已取消", "未应答", "对方无应答",
                          "对方已拒绝", "已拒绝", "对方忙线中", "忙线未接听",
                          "未接通", 0};
    for (int i = 0; keys[i]; i++) {
        const char *k = keys[i]; const char *p = m;
        while (*p) {
            const char *q = p; const char *kk = k;
            while (*kk && *q == *kk) { q++; kk++; }
            if (!*kk) return true;
            p++;
        }
    }
    return false;
}

// 生成后缀文本，失败返回 0
static id buildSuffix(const voipRow *r) {
    if (!r->ok || r->inviteid64 <= 0) return 0;
    double start = (r->inviteid64 >= 1000000000000LL) ? (double)r->inviteid64 / 1000.0 : (double)r->inviteid64;
    double ring = (double)r->timestamp - start - (double)r->duration;
    if (ring < 0) ring = 0;
    if (ring < (double)g_minSecs) return 0;
    if (ring > 3600.0) return 0;  // 异常值保护
    char d[40];
    fmtDuration(ring, d, sizeof(d));
    if (g_style == 1) return mkstr("\n呼叫 ");
    // style 0: " · 呼叫 26秒"
    char buf[96]; int n = 0;
    const char *pre = " · 呼叫 ";
    while (*pre && n < 90) buf[n++] = *pre++;
    int i = 0; while (d[i] && n < 95) buf[n++] = d[i++];
    buf[n] = 0;
    return mkstr(buf);
}

// ─────────────────────────────────────────────────────────────
// Hook：UILabel / MMUILabel 的 setText: —— 精准拦截气泡文本
// 通过「文本内容 + 上下文类名」双重判定，避免污染其它 UI
// ─────────────────────────────────────────────────────────────
static IMP orig_setText_UILabel;
static IMP orig_setText_MMUILabel;

// 已处理标记（避免同一个 label 反复查库）：用对象指针做键的简易哈希
#define TAGCAP 64
static void *tagKeys[TAGCAP];
static unsigned long tagVals[TAGCAP];
static int tagCount = 0;

static bool tagGet(void *k, unsigned long *out) {
    for (int i = 0; i < tagCount; i++) if (tagKeys[i] == k) { *out = tagVals[i]; return true; }
    return false;
}
static void tagSet(void *k, unsigned long v) {
    for (int i = 0; i < tagCount; i++) if (tagKeys[i] == k) { tagVals[i] = v; return; }
    if (tagCount < TAGCAP) { tagKeys[tagCount] = k; tagVals[tagCount] = v; tagCount++; }
}

// 简易 strstr（避免 libc 声明）—— 必须先于所有使用者声明
// 简易 strstr（避免 libc 声明）
static const char *strstr_(const char *h, const char *n) {
    if (!h || !n) return 0;
    if (!*n) return h;
    for (; *h; h++) {
        const char *a = h, *b = n;
        while (*a && *b && *a == *b) { a++; b++; }
        if (!*b) return h;
    }
    return 0;
}
static long long g_curSvrId = 0;
static long long g_curRoomId = 0;
static int       g_curValid = 0;

// 从 ViewModel / MsgWrap 上尽力取 svrid 与 roomid
static void extractIds(id obj) {
    if (!obj) return;
    const char *cn = object_getClassName(obj);
    if (!cn) return;
    // CMessageWrap / VoIPBubbleMsg / VoIPBubbleMessageViewModel 都可能
    static const char *selSvr[] = {"svrid", "svrId", "mesSvrID", "msgSvrID", "m_n64MesSvrID", 0};
    static const char *selRoom[] = {"roomid", "roomId", "m_roomId", 0};
    for (int i = 0; selSvr[i]; i++) {
        SEL s = sel_registerName(selSvr[i]);
        if (class_getMethodImplementation(object_getClass(obj), s)) {
            id v = msg(obj, s);
            if (v) { long long n = numLL(v); if (n > 0) { g_curSvrId = n; g_curValid = 1; break; } }
        }
    }
    for (int i = 0; selRoom[i]; i++) {
        SEL s = sel_registerName(selRoom[i]);
        if (class_getMethodImplementation(object_getClass(obj), s)) {
            id v = msg(obj, s);
            if (v) { long long n = numLL(v); if (n > 0) { g_curRoomId = n; g_curValid = 1; break; } }
        }
    }
}

// 尝试在一个对象树里找 CMessageWrap / VoIPBubbleMsg
static void digForMsg(id root, int depth) {
    if (!root || depth > 4) return;
    const char *cn = object_getClassName(root);
    if (cn && (strstr_(cn, "MessageWrap") || strstr_(cn, "VoIPBubbleMsg") ||
               strstr_(cn, "VoIPBubbleMessage") || strstr_(cn, "MessageViewModel"))) {
        extractIds(root);
        if (g_curValid) return;
    }
    // 常见容器属性
    static const char *props[] = {"messageWrap", "msgWrap", "msg", "message",
                                  "bubbleMsg", "voipBubbleMsg", "viewModel",
                                  "messageViewModel", "dataItem", 0};
    for (int i = 0; props[i]; i++) {
        SEL s = sel_registerName(props[i]);
        Class c = object_getClass(root);
        if (c && class_getMethodImplementation(c, s)) {
            id v = msg(root, s);
            if (v) digForMsg(v, depth + 1);
            if (g_curValid) return;
        }
    }
}


static id processText(id label, id text) {
    if (!text) return text;
    if (!g_enabled) return text;
    if (g_curValid == 0) return text;

    const char *cs = cstr(text);
    if (!cs || !cs[0]) return text;
    // 只处理「未接通」类文案
    if (!isMissedType(cs)) return text;

    // 防重复：同一个 label 已经加过
    unsigned long tagged = 0;
    if (tagGet((void *)label, &tagged) && tagged == slen(text)) return text;

    voipRow r;
    r.ok = 0;
    if (g_curSvrId > 0) r = queryBySvrId(g_curSvrId);
    if (!r.ok && g_curRoomId > 0) r = queryByRoomId(g_curRoomId);
    if (!r.ok) return text;

    id suf = buildSuffix(&r);
    if (!suf) return text;

    tagSet((void *)label, slen(text) + slen(suf));
    return cat(text, suf);
}

static void my_setText_UILabel(id self, SEL _cmd, id text) {
    id t = processText(self, text);
    ((void (*)(id, SEL, id))orig_setText_UILabel)(self, _cmd, t);
}
static void my_setText_MMUILabel(id self, SEL _cmd, id text) {
    id t = processText(self, text);
    ((void (*)(id, SEL, id))orig_setText_MMUILabel)(self, _cmd, t);
}

// hook 气泡 cell：进入时抓 svrid/roomid，离开时清空
static void hookCell(Class cellCls, const char *selName, const char *types) {
    SEL s = sel_registerName(selName);
    Class c = cellCls;
    // 沿继承链找到实现者
    for (int depth = 0; depth < 8 && c; depth++) {
        IMP orig = class_getMethodImplementation(c, s);
        if (!orig) break;
        // 找「真正的」实现：如果 c 自己实现了，就用它
        // 这里简单处理：只在 cellCls 自身或其父类实现处 hook
        break;
    }
}

static IMP orig_configWithMsg = 0;
static void my_configWithMsg(id self, SEL _cmd, id msgObj) {
    g_curValid = 0; g_curSvrId = 0; g_curRoomId = 0;
    digForMsg(msgObj, 0);
    if (!g_curValid) digForMsg(self, 0);
    ((void (*)(id, SEL, id))orig_configWithMsg)(self, _cmd, msgObj);
}

static IMP orig_configWithMessageWrap = 0;
static void my_configWithMessageWrap(id self, SEL _cmd, id wrap) {
    g_curValid = 0; g_curSvrId = 0; g_curRoomId = 0;
    digForMsg(wrap, 0);
    if (!g_curValid) digForMsg(self, 0);
    ((void (*)(id, SEL, id))orig_configWithMessageWrap)(self, _cmd, wrap);
}

static IMP orig_setMessageViewModel = 0;
static void my_setMessageViewModel(id self, SEL _cmd, id vm) {
    g_curValid = 0; g_curSvrId = 0; g_curRoomId = 0;
    digForMsg(vm, 0);
    if (!g_curValid) digForMsg(self, 0);
    ((void (*)(id, SEL, id))orig_setMessageViewModel)(self, _cmd, vm);
}

// ─────────────────────────────────────────────────────────────
// 构造函数：安装 hook
// ─────────────────────────────────────────────────────────────
static void install(void);

__attribute__((constructor))
static void WXVoipRingInit(void) {
    loadConfig();
    install();
}

static void hookOneMethod(Class cls, const char *sel, IMP newImp, IMP *saveOrig, const char *types) {
    if (!cls) return;
    SEL s = sel_registerName(sel);
    // 先沿继承链找原始实现
    Class c = cls;
    IMP orig = 0;
    for (int i = 0; i < 10 && c; i++) {
        // 用 class_getMethodImplementation 会返回继承的，够用
        orig = class_getMethodImplementation(c, s);
        if (orig) break;
        c = class_getSuperclass(c);
    }
    if (!orig) return;
    if (saveOrig) *saveOrig = orig;
    class_addMethod(cls, s, newImp, types);
}

static void install(void) {
    // 1) hook UILabel / MMUILabel setText:
    Class cUILabel = objc_getClass("UILabel");
    Class cMMUILabel = objc_getClass("MMUILabel");
    if (cUILabel) {
        SEL s = sel_registerName("setText:");
        orig_setText_UILabel = class_getMethodImplementation(cUILabel, s);
        if (orig_setText_UILabel)
            class_addMethod(cUILabel, s, (IMP)my_setText_UILabel, "v@:@");
    }
    if (cMMUILabel && cMMUILabel != cUILabel) {
        SEL s = sel_registerName("setText:");
        orig_setText_MMUILabel = class_getMethodImplementation(cMMUILabel, s);
        if (orig_setText_MMUILabel && orig_setText_MMUILabel != orig_setText_UILabel)
            class_addMethod(cMMUILabel, s, (IMP)my_setText_MMUILabel, "v@:@");
        else
            orig_setText_MMUILabel = 0;
    }

    // 2) hook 气泡 cell 的配置方法，取 svrid / roomid
    const char *cellClasses[] = {
        "VoIPBubbleMessageCellView",
        "AppRingBackMessageCellView",
        0
    };
    for (int i = 0; cellClasses[i]; i++) {
        Class cc = objc_getClass(cellClasses[i]);
        if (!cc) continue;
        hookOneMethod(cc, "configWithMsg:", (IMP)my_configWithMsg, &orig_configWithMsg, "v@:@");
        hookOneMethod(cc, "configWithMessageWrap:", (IMP)my_configWithMessageWrap, &orig_configWithMessageWrap, "v@:@");
        hookOneMethod(cc, "setMessageViewModel:", (IMP)my_setMessageViewModel, &orig_setMessageViewModel, "v@:@");
    }
}
