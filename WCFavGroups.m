// WCFavGroups.m  v3.7.11
// 微信收藏分组插件（自签注入版，纯运行时，不依赖 Substrate）
// v1.1 针对最新版微信实测修复（不再依赖旧版头文件）：
//   - 标题/字段全部改用运行时内省读取 ivar，避免 KVC description 陷阱
//   - 原生收藏列表长按 -> 弹出「加入分组」菜单（自己的手势，不动微信的菜单）
//   - 分组页点某条收藏 -> 回到原生列表并模拟点击对应行（走微信自己的打开逻辑，不再乱调方法，避免闪退）
//   - 所有调微信内部对象的代码都做异常保护：最坏情况是功能不可用，绝不闪退

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

#pragma mark - 基础工具（全部异常保护）

static id WCFMsg(id obj, SEL sel) {
    if (!obj || !sel) return nil;
    @try { if ([obj respondsToSelector:sel]) return ((id (*)(id, SEL))objc_msgSend)(obj, sel); }
    @catch (__unused id e) {}
    return nil;
}
static id WCFMsgArg(id obj, SEL sel, id arg) {
    if (!obj || !sel) return nil;
    @try { if ([obj respondsToSelector:sel]) return ((id (*)(id, SEL, id))objc_msgSend)(obj, sel, arg); }
    @catch (__unused id e) {}
    return nil;
}
static id WCFIvar(id obj, const char *name) {
    if (!obj || !name) return nil;
    @try {
        Ivar iv = class_getInstanceVariable([obj class], name);
        if (!iv) return nil;
        // 关键：只读对象型 ivar。数字/结构体字段用 object_getIvar 读出来是假指针，
        // 一发消息就 SIGBUS（@try 也拦不住信号），3.7.3 就是崩在这里
        const char *t = ivar_getTypeEncoding(iv);
        if (!t || t[0] != '@') return nil;
        return object_getIvar(obj, iv);
    } @catch (__unused id e) {}
    return nil;
}
static unsigned long long WCFIvarULong(id obj, const char *name) {
    if (!obj || !name) return 0;
    @try {
        Ivar iv = class_getInstanceVariable([obj class], name);
        if (!iv) return 0;
        const char *t = ivar_getTypeEncoding(iv);
        void *ptr = (void *)((char *)(__bridge void *)obj + ivar_getOffset(iv));
        if (t[0] == 'Q' || t[0] == 'L') return *(unsigned long long *)ptr;
        if (t[0] == 'I') return *(unsigned int *)ptr;
        if (t[0] == 'q' || t[0] == 'l') return (unsigned long long)*(long long *)ptr;
        if (t[0] == 'i') return (unsigned long long)*(int *)ptr;
    } @catch (__unused id e) {}
    return 0;
}
static NSString *WCFIvarStr(id obj, const char *name) {
    id v = WCFIvar(obj, name);
    return ([v isKindOfClass:[NSString class]] && [(NSString *)v length]) ? v : nil;
}
static NSString *WCFKeyStr(id obj, NSString *key) { // KVC 读字符串（避开 description）
    if ([key isEqualToString:@"description"]) return nil;
    @try {
        id v = [obj valueForKey:key];
        if ([v isKindOfClass:[NSString class]] && [(NSString *)v length]) return v;
    } @catch (__unused id e) {}
    return nil;
}

#pragma mark - 分组存储

@interface WCFStore : NSObject
@property (nonatomic, strong) NSMutableArray<NSString *> *groups;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *map;
+ (instancetype)shared;
- (void)save;
- (NSString *)keyOfItem:(id)item;
- (NSString *)groupOfItem:(id)item;
@end

static BOOL gStoreWriteOK = YES;      // 供诊断：上次写盘是否成功
static NSString *gStorePath = nil;    // 供诊断：实际存储路径

@implementation WCFStore
+ (NSString *)docsDir {
    // 用系统文档目录 API 解析真实容器（自签注入环境下 NSHomeDirectory() 拼接可能指错地方）
    NSArray *dirs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    NSString *d = dirs.firstObject;
    if (!d.length) d = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
    return d;
}
+ (NSString *)path { return [[WCFStore docsDir] stringByAppendingPathComponent:@"WCFavGroups.plist"]; }
+ (instancetype)shared {
    static WCFStore *s; static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [WCFStore new];
        gStorePath = [WCFStore path];
        // 诊断实测：他的环境里 plist 文件会被清掉（写成功过、回读也对，过后文件却没了），
        // 而 NSUserDefaults 镜像活了下来。所以两个来源都读，取分组更多的那份（镜像通常是赢家）
        NSDictionary *fd = [NSDictionary dictionaryWithContentsOfFile:gStorePath];
        NSDictionary *md = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"WCFStoreMirror"];
        NSDictionary *d = nil;
        NSUInteger fc = [fd isKindOfClass:[NSDictionary class]] ? [(NSArray *)(fd[@"groups"] ?: @[]) count] : 0;
        NSUInteger mc = [md isKindOfClass:[NSDictionary class]] ? [(NSArray *)(md[@"groups"] ?: @[]) count] : 0;
        if (mc >= fc && mc > 0) d = md;
        else if (fc > 0) d = fd;
        else d = [md isKindOfClass:[NSDictionary class]] ? md : fd;
        s.groups = [(d[@"groups"] ?: @[]) mutableCopy];
        s.map = [(d[@"map"] ?: @{}) mutableCopy];
    });
    return s;
}
- (void)save {
    NSDictionary *payload = @{@"groups": self.groups ?: @[], @"map": self.map ?: @{}};
    NSString *p = [WCFStore path];
    gStorePath = p;
    BOOL ok = [payload writeToFile:p atomically:YES];
    if (ok) { // 写后回读校验，确认真的落盘了
        NSDictionary *back = [NSDictionary dictionaryWithContentsOfFile:p];
        ok = [back isKindOfClass:[NSDictionary class]] && [(NSArray *)(back[@"groups"] ?: @[]) count] == [(NSArray *)payload[@"groups"] count];
    }
    gStoreWriteOK = ok;
    // 无论文件写没写成，都同步镜像一份到 NSUserDefaults（在应用自己的偏好里，必定持久）
    [[NSUserDefaults standardUserDefaults] setObject:payload forKey:@"WCFStoreMirror"];
    [[NSUserDefaults standardUserDefaults] synchronize];
}
- (NSString *)keyOfItem:(id)item {
    unsigned long long lid = WCFIvarULong(item, "_localId");
    if (!lid) { @try { id v = [item valueForKey:@"localId"]; if ([v isKindOfClass:[NSNumber class]]) lid = [v unsignedLongLongValue]; } @catch (__unused id e) {} }
    if (lid) return [NSString stringWithFormat:@"L%llu", lid];
    unsigned long long fid = WCFIvarULong(item, "_favId");
    if (!fid) { @try { id v = [item valueForKey:@"favId"]; if ([v isKindOfClass:[NSNumber class]]) fid = [v unsignedLongLongValue]; } @catch (__unused id e) {} }
    if (fid) return [NSString stringWithFormat:@"F%llu", fid];
    return nil;
}
- (NSString *)groupOfItem:(id)item {
    NSString *k = [self keyOfItem:item];
    return k ? self.map[k] : nil;
}
@end

#pragma mark - 偏好

static BOOL WCFPref(NSString *key, BOOL dflt) {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    return [d objectForKey:key] ? [d boolForKey:key] : dflt;
}
static void WCFSetPref(NSString *key, BOOL v) {
    [[NSUserDefaults standardUserDefaults] setBool:v forKey:key];
    [[NSUserDefaults standardUserDefaults] synchronize];
}
static BOOL WCFEnabled(void)    { return WCFPref(@"WCFEnabled", YES); }
static BOOL WCFShowButton(void) { return WCFPref(@"WCFShowButton", YES); }
static BOOL WCFShowCount(void)  { return WCFPref(@"WCFShowCount", YES); }

@interface WCFSettingsViewController : UIViewController @end
@interface WCFGroupManagerViewController : UIViewController @end

#pragma mark - 收藏数据

static NSArray *WCFFetchAllFavorites(void) {
    Class svcCls = NSClassFromString(@"MMServiceCenter");
    id center = nil;
    for (NSString *name in @[@"defaultCenter", @"sharedInstance", @"defaultServiceCenter"]) {
        SEL sel = NSSelectorFromString(name);
        if ([(id)svcCls respondsToSelector:sel]) { center = WCFMsg(svcCls, sel); if (center) break; }
    }
    if (!center) return @[];
    id mgr = WCFMsgArg(center, NSSelectorFromString(@"getService:"), NSClassFromString(@"FavoritesMgr"));
    if (!mgr) return @[];
    SEL sel = NSSelectorFromString(@"getFavoritesItemFrom:Limit:");
    if (![mgr respondsToSelector:sel]) return @[];
    @try {
        id list = ((id (*)(id, SEL, unsigned long, unsigned long))objc_msgSend)(mgr, sel, 0, 100000);
        if ([list isKindOfClass:[NSArray class]]) return list;
    } @catch (__unused id e) {}
    return @[];
}


#pragma mark - 条目解析（标题/预览/来源/类型/时间/缩略图）

static void WCFEnumerateIvars(id obj, void (^block)(const char *name, BOOL *stop)); // 定义在后面的集成段

static BOOL WCFJunkString(NSString *s) {
    if (!s.length) return YES;
    if ([s hasPrefix:@"http"]) return YES;
    if ([s containsString:@".htm"] || [s containsString:@".md"] || [s containsString:@"pic_hd"] || [s containsString:@"WeNoteHtmlFile"]) return YES;
    // ID 样字符串：够长、只有 [0-9a-zA-Z-_.]、含数字、无空格
    if (s.length >= 20 && [s rangeOfString:@" "].location == NSNotFound) {
        NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ-_."];
        if ([[s stringByTrimmingCharactersInSet:allowed] length] == 0) {
            NSCharacterSet *digits = [NSCharacterSet decimalDigitCharacterSet];
            if ([s rangeOfCharacterFromSet:digits].location != NSNotFound) return YES;
        }
    }
    return NO;
}

// 全量扫描对象及其数据段里的字符串（预览打分用）
static void WCFCollectStringsFrom(id obj, NSMutableArray *out, int depth) {
    if (!obj || depth > 2) return;
    if ([obj isKindOfClass:[NSString class]]) { [out addObject:obj]; return; }
    if ([obj isKindOfClass:[NSArray class]]) {
        for (id e in (NSArray *)obj) WCFCollectStringsFrom(e, out, depth + 1);
        return;
    }
    WCFEnumerateIvars(obj, ^(const char *name, BOOL *stop) {
        id v = WCFIvar(obj, name);
        if ([v isKindOfClass:[NSString class]]) [out addObject:v];
        else if ([v isKindOfClass:[NSArray class]]) WCFCollectStringsFrom(v, out, depth + 1);
    });
}
static NSArray *WCFCollectStrings(id item) {
    NSMutableArray *out = [NSMutableArray array];
    WCFCollectStringsFrom(item, out, 0);
    id dl = WCFIvar(item, "_dataList");
    if ([dl isKindOfClass:[NSArray class]]) WCFCollectStringsFrom(dl, out, 0);
    return out;
}

static unsigned long long WCFItemTime(id item) {
    unsigned long long t = WCFIvarULong(item, "_editTime");
    if (!t) t = WCFIvarULong(item, "_srcCreateTime");
    if (!t) t = WCFIvarULong(item, "_updateTime");
    return t;
}
static long WCFItemType(id item) {
    long t = (long)WCFIvarULong(item, "_type");
    if (!t) {
        id v = WCFKeyStr(item, @"type");
        t = v ? [v longLongValue] : 0;
    }
    return t;
}
static BOOL WCFItemStarred(id item) {
    return WCFIvarULong(item, "_starType") > 0 || WCFIvar(item, "_starBizKey") != nil;
}

static NSString *WCFTypeName(long t) {
    switch (t) {
        case 1: return @"文字";
        case 2: return @"图片";
        case 3: return @"语音";
        case 4: return @"视频";
        case 5: return @"链接";
        case 6: return @"位置";
        case 7: return @"文件";
        case 8: return @"音乐";
        case 10: case 14: return @"聊天记录";
        case 18: return @"笔记";
        default: return @"收藏";
    }
}
static NSString *WCFItemTypeLabel(id item) {
    return WCFTypeName(WCFItemType(item));
}

// 标题：多字段打分取最长的不含垃圾的文本，只取第一行、不超过 50 字
static NSString *WCFItemTitleRaw(id item) {
    NSMutableArray *cands = [NSMutableArray array];
    NSString *t = WCFIvarStr(item, "_title");
    if (t.length) [cands addObject:t];
    NSString *d = WCFIvarStr(item, "_desc");
    if (d.length) [cands addObject:d];
    id dl = WCFIvar(item, "_dataList");
    if ([dl isKindOfClass:[NSArray class]]) {
        for (id f in (NSArray *)dl) {
            for (NSString *k in @[@"_dataTitle", @"_dataDesc", @"_srcMsgContent"]) {
                NSString *s = WCFIvarStr(f, [k UTF8String]);
                if (s.length) [cands addObject:s];
            }
        }
    }
    NSString *best = nil;
    for (NSString *c in cands) {
        if (WCFJunkString(c)) continue;
        NSString *first = [[c componentsSeparatedByString:@"\n"] firstObject];
        first = [first stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (!first.length) continue;
        if (!best || first.length > best.length) best = first;
    }
    return best;
}
static NSString *WCFItemTitle(id item) {
    NSString *raw = WCFItemTitleRaw(item);
    if (raw.length) {
        if (raw.length > 50) raw = [[raw substringToIndex:50] stringByAppendingString:@"…"];
        return raw;
    }
    return WCFItemTypeLabel(item);
}

// 预览：对全部候选文本打分、取最丰富的一段；同行里去掉标题前缀
static NSString *WCFItemPreview(id item, NSString *title) {
    NSMutableArray *cands = [NSMutableArray array];
    NSString *d = WCFIvarStr(item, "_desc");
    if (d.length) [cands addObject:d];
    id dl = WCFIvar(item, "_dataList");
    if ([dl isKindOfClass:[NSArray class]]) {
        for (id f in (NSArray *)dl) {
            for (NSString *k in @[@"_srcMsgContent", @"_dataDesc", @"_dataTitle", @"_content"]) {
                NSString *s = WCFIvarStr(f, [k UTF8String]);
                if (s.length) [cands addObject:s];
            }
        }
    }
    [cands addObjectsFromArray:WCFCollectStrings(item)];
    NSString *best = nil;
    for (NSString *c in cands) {
        if (WCFJunkString(c)) continue;
        NSString *s = [c stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (s.length < 2) continue;
        if (title.length && [s isEqualToString:title]) continue;
        if (!best || s.length > best.length) best = s;
    }
    if (!best.length) return nil;
    // 同行去掉标题前缀
    if (title.length && [best hasPrefix:title]) {
        best = [best substringFromIndex:title.length];
        best = [best stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    }
    NSArray *lines = [best componentsSeparatedByString:@"\n"];
    NSMutableArray *kept = [NSMutableArray array];
    for (NSString *ln in lines) {
        NSString *tr = [ln stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (tr.length) [kept addObject:tr];
        if (kept.count >= 2) break;
    }
    NSString *out = [kept componentsJoinedByString:@"\n"];
    if (out.length > 200) out = [[out substringToIndex:200] stringByAppendingString:@"…"];
    return out.length ? out : nil;
}

// 来源：数据段里的群聊名 → 条目真实聊天名 → _fromUsr 的好友备注/昵称（解不出来就隐藏，绝不显示原始 wxid）
static NSString *WCFItemSource(id item) {
    id dl = WCFIvar(item, "_dataList");
    if ([dl isKindOfClass:[NSArray class]]) {
        for (id f in (NSArray *)dl) {
            NSString *cn = WCFIvarStr(f, "_srcChatName");
            if (cn.length) return cn;
        }
    }
    NSString *rcn = WCFIvarStr(item, "_realChatName");
    if (rcn.length) return rcn;
    NSString *wxid = WCFIvarStr(item, "_fromUsr");
    if (!wxid.length) return nil;
    Class svcCls = NSClassFromString(@"MMServiceCenter");
    id center = nil;
    for (NSString *name in @[@"defaultCenter", @"sharedInstance", @"defaultServiceCenter"]) {
        SEL sel = NSSelectorFromString(name);
        if ([(id)svcCls respondsToSelector:sel]) { center = WCFMsg(svcCls, sel); if (center) break; }
    }
    if (!center) return nil;
    id mgr = WCFMsgArg(center, NSSelectorFromString(@"getService:"), NSClassFromString(@"CContactMgr"));
    if (!mgr) return nil;
    id contact = WCFMsgArg(mgr, NSSelectorFromString(@"getContactByName:"), wxid);
    if (!contact) return nil;
    NSString *remark = WCFIvarStr(contact, "m_nsRemark") ?: WCFKeyStr(contact, @"m_nsRemark");
    NSString *nick = WCFIvarStr(contact, "m_nsNickName") ?: WCFKeyStr(contact, @"m_nsNickName");
    NSString *s = remark.length ? remark : nick;
    return s.length ? s : nil;
}

static NSString *WCFRelDate(unsigned long long ts) {
    if (!ts) return @"";
    NSDate *d = [NSDate dateWithTimeIntervalSince1970:(NSTimeInterval)ts];
    NSCalendar *cal = [NSCalendar currentCalendar];
    NSDate *now = [NSDate date];
    NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
    if ([cal isDateInToday:d]) {
        fmt.dateFormat = @"HH:mm";
    } else if ([cal isDateInYesterday:d]) {
        fmt.dateFormat = @"'昨天' HH:mm";
    } else {
        NSDateComponents *dc = [cal components:NSCalendarUnitDay fromDate:d toDate:now options:0];
        if (dc.day < 7) {
            fmt.dateFormat = @"EEEE";
        } else if ([cal component:NSCalendarUnitYear fromDate:d] == [cal component:NSCalendarUnitYear fromDate:now]) {
            fmt.dateFormat = @"M月d日";
        } else {
            fmt.dateFormat = @"yyyy年M月d日";
        }
    }
    return [fmt stringFromDate:d];
}

#pragma mark - 缩略图发现（运行时在沙盒里按 dataId 找文件，CDN 兜底）

static NSMutableDictionary *gThumbFiles = nil;
static NSMutableSet *gThumbLoading = nil;

static id WCFThumbField(id item) {
    id dl = WCFIvar(item, "_dataList");
    if (![dl isKindOfClass:[NSArray class]]) return nil;
    for (id f in (NSArray *)dl) {
        long long dt = (long long)WCFIvarULong(f, "_dataType");
        if (dt == 2 || dt == 4) return f;
    }
    return nil;
}

static NSString *WCFSearchThumbFile(id field) {
    NSArray *ids = @[
        WCFIvarStr(field, "_dataId") ?: @"",
        WCFIvarStr(field, "_thumbMd5") ?: @"",
        WCFIvarStr(field, "_dataMd5") ?: @"",
    ];
    NSMutableArray *need = [NSMutableArray array];
    for (NSString *s in ids) if (s.length >= 8) [need addObject:s];
    if (!need.count) return nil;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray *roots = @[
        [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject],
        [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES) firstObject],
    ];
    __block NSString *found = nil;
    __block NSInteger visited = 0;
    for (NSString *root in roots) {
        if (!root.length || found) break;
        NSDirectoryEnumerator *en = [fm enumeratorAtPath:root];
        NSString *rel = nil;
        while ((rel = [en nextObject])) {
            if (found) break;
            if (++visited > 20000) break;
            NSString *name = [rel lastPathComponent];
            for (NSString *idn in need) {
                if ([name containsString:idn]) {
                    NSString *full = [root stringByAppendingPathComponent:rel];
                    NSDictionary *attrs = [fm attributesOfItemAtPath:full error:nil];
                    unsigned long long sz = [attrs[NSFileSize] unsignedLongLongValue];
                    if (sz > 0 && sz < 8 * 1024 * 1024) found = full;
                    break;
                }
            }
            // 只下钻 6 层
            if ([rel pathComponents].count > 6) [en skipDescendants];
        }
    }
    return found;
}

static id WCFFavMgr(void); // 定义在后面的动作段
static NSMutableSet *gThumbDownloadTriggered = nil;
// 本地没图时触发微信自己的收藏下载（新容器里媒体文件还没下下来，搜不到是正常的）；
// 下回来后清掉“没图”的标记、刷列表重新搜
static void WCFTriggerThumbDownload(id item, id field) {
    NSString *did = WCFIvarStr(field, "_dataId");
    if (!did.length) return;
    if (!gThumbDownloadTriggered) gThumbDownloadTriggered = [NSMutableSet set];
    if ([gThumbDownloadTriggered containsObject:did]) return;
    [gThumbDownloadTriggered addObject:did];
    id mgr = WCFFavMgr();
    SEL s = NSSelectorFromString(@"startDownloadFavoritesItem:IsPriority:");
    if (mgr && [mgr respondsToSelector:s]) {
        @try { ((void (*)(id, SEL, id, BOOL))objc_msgSend)(mgr, s, item, NO); } @catch (__unused id e) {}
    }
    for (NSNumber *n in @[@5.0, @12.0]) {
        double delay = [n doubleValue];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (gThumbFiles) [gThumbFiles removeObjectForKey:did];
            [[NSNotificationCenter defaultCenter] postNotificationName:@"WCFThumbFound" object:nil];
        });
    }
}
static void WCFLoadThumbURL(id field) {
    NSString *did = WCFIvarStr(field, "_dataId");
    NSString *urlStr = WCFIvarStr(field, "_cdnThumbUrl");
    if (!did.length || ![urlStr hasPrefix:@"http"]) return;
    if (!gThumbLoading) gThumbLoading = [NSMutableSet set];
    if ([gThumbLoading containsObject:did]) return;
    [gThumbLoading addObject:did];
    NSURL *url = [NSURL URLWithString:urlStr];
    if (!url) return;
    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [gThumbLoading removeObject:did];
            if (data.length) {
                UIImage *im = [UIImage imageWithData:data];
                if (im) {
                    if (!gThumbFiles) gThumbFiles = [NSMutableDictionary dictionary];
                    gThumbFiles[did] = im;
                    [[NSNotificationCenter defaultCenter] postNotificationName:@"WCFThumbFound" object:nil];
                }
            }
        });
    }];
    [task resume];
}

// 缩略图搜索专用串行队列：文件遍历放后台跑，主线程只管显示
// （3.7.9 在主线程全盘遍历、还把上限放到 20000，滚列表时每个没图的卡片都卡一帧）
static dispatch_queue_t WCFThumbQueue(void) {
    static dispatch_queue_t q = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        q = dispatch_queue_create("com.wcfavgroups.thumb", DISPATCH_QUEUE_SERIAL);
    });
    return q;
}

static UIImage *WCFItemThumb(id item) {
    id f = WCFThumbField(item);
    if (!f) return nil;
    NSString *did = WCFIvarStr(f, "_dataId");
    if (did.length) {
        if (!gThumbFiles) gThumbFiles = [NSMutableDictionary dictionary];
        id cached = gThumbFiles[did];
        if ([cached isKindOfClass:[UIImage class]]) return cached;
        if (cached == (id)[NSNull null]) return nil; // 本地搜过、没图；下载已触发过
    }
    // 没缓存过：后台搜文件，主线程不堵；搜到发通知刷新列表
    if (!gThumbLoading) gThumbLoading = [NSMutableSet set];
    NSString *key = did.length ? did : [NSString stringWithFormat:@"%p", f];
    if ([gThumbLoading containsObject:key]) return nil;
    [gThumbLoading addObject:key];
    dispatch_async(WCFThumbQueue(), ^{
        NSString *path = WCFSearchThumbFile(f);
        NSString *url = WCFIvarStr(f, "_cdnThumbUrl");
        dispatch_async(dispatch_get_main_queue(), ^{
            [gThumbLoading removeObject:key];
            if (path.length) {
                UIImage *im = [UIImage imageWithContentsOfFile:path];
                if (im) {
                    if (did.length) gThumbFiles[did] = im;
                    [[NSNotificationCenter defaultCenter] postNotificationName:@"WCFThumbFound" object:nil];
                    return;
                }
            }
            if ([url hasPrefix:@"http"]) {
                WCFLoadThumbURL(f);
                return; // 异步回来会发 WCFThumbFound 通知刷新列表
            }
            // 本地没有、CDN 又不是直链：让微信自己把文件下下来，几秒后重搜
            WCFTriggerThumbDownload(item, f);
            if (did.length) gThumbFiles[did] = [NSNull null];
        });
    });
    return nil;
}

#pragma mark - 加入分组选择页

@interface WCFGroupPickerViewController : UIViewController <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) id item;
@property (nonatomic, strong) NSArray *items; // 多选批量时为多条；单条时可空
@property (nonatomic, copy) void (^done)(void);
@property (nonatomic, strong) UITableView *table;
@property (nonatomic, strong) UITextField *searchField;
@property (nonatomic, strong) NSArray *shown;
@end
@implementation WCFGroupPickerViewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"加入分组";
    self.view.backgroundColor = [UIColor systemBackgroundColor];
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"取消" style:UIBarButtonItemStylePlain target:self action:@selector(onCancel)];
    self.table = [[UITableView alloc] initWithFrame:self.view.bounds style:UITableViewStyleInsetGrouped];
    self.table.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.table.dataSource = self;
    self.table.delegate = self;
    UIView *header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, self.view.bounds.size.width, 108)];
    UILabel *titleLbl = [[UILabel alloc] initWithFrame:CGRectMake(20, 10, header.bounds.size.width - 40, 24)];
    titleLbl.text = self.items.count > 1 ? [NSString stringWithFormat:@"已选 %lu 条收藏", (unsigned long)self.items.count] : WCFItemTitle(self.item);
    titleLbl.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    titleLbl.lineBreakMode = NSLineBreakByTruncatingTail;
    [header addSubview:titleLbl];
    NSString *cur = [[WCFStore shared] groupOfItem:self.item];
    UILabel *curLbl = [[UILabel alloc] initWithFrame:CGRectMake(20, 36, header.bounds.size.width - 40, 18)];
    curLbl.text = self.items.count > 1 ? @"将统一设置到所选分组" : (cur ? [NSString stringWithFormat:@"当前分组：%@", cur] : @"尚未分组");
    curLbl.font = [UIFont systemFontOfSize:12];
    curLbl.textColor = [UIColor secondaryLabelColor];
    [header addSubview:curLbl];
    self.searchField = [[UITextField alloc] initWithFrame:CGRectMake(16, 60, header.bounds.size.width - 32, 38)];
    self.searchField.placeholder = @"搜索分组";
    self.searchField.backgroundColor = [UIColor secondarySystemBackgroundColor];
    self.searchField.layer.cornerRadius = 9;
    self.searchField.font = [UIFont systemFontOfSize:14];
    self.searchField.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 12, 1)];
    self.searchField.leftViewMode = UITextFieldViewModeAlways;
    self.searchField.clearButtonMode = UITextFieldViewModeWhileEditing;
    self.searchField.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [self.searchField addTarget:self action:@selector(onSearchChange) forControlEvents:UIControlEventEditingChanged];
    [header addSubview:self.searchField];
    self.table.tableHeaderView = header;
    [self.view addSubview:self.table];
    [self refilter];
}
- (void)onCancel { [self dismissViewControllerAnimated:YES completion:nil]; }
- (void)onSearchChange { [self refilter]; [self.table reloadData]; }
- (void)refilter {
    NSString *q = [self.searchField.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    NSArray *all = [WCFStore shared].groups;
    if (!q.length) { self.shown = all; return; }
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *g in all) if ([g localizedCaseInsensitiveContainsString:q]) [out addObject:g];
    self.shown = out;
}
- (void)finish { if (self.done) self.done(); [self dismissViewControllerAnimated:YES completion:nil]; }
- (void)assignTo:(NSString *)grp {
    WCFStore *st = [WCFStore shared];
    NSArray *targets = self.items.count ? self.items : @[self.item];
    for (id it in targets) {
        NSString *key = [st keyOfItem:it];
        if (!key) continue;
        if (grp) st.map[key] = grp; else [st.map removeObjectForKey:key];
    }
    [st save];
    [self finish];
}
- (void)createAndAssign {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"新建分组" message:nil preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) { tf.placeholder = @"分组名"; }];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [ac addAction:[UIAlertAction actionWithTitle:@"创建并加入" style:UIAlertActionStyleDefault handler:^(UIAlertAction *b) {
        NSString *name = [ac.textFields.firstObject.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (!name.length) return;
        WCFStore *st = [WCFStore shared];
        if (![st.groups containsObject:name]) [st.groups addObject:name];
        [self assignTo:name];
    }]];
    [self presentViewController:ac animated:YES completion:nil];
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return 2; }
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s {
    if (s == 0) {
        if (self.items.count > 1) {
            for (id it in self.items) if ([[WCFStore shared] groupOfItem:it]) return 2;
            return 1;
        }
        return [[WCFStore shared] groupOfItem:self.item] ? 2 : 1;
    }
    return (NSInteger)self.shown.count;
}
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *cell = [tv dequeueReusableCellWithIdentifier:@"p"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"p"];
    cell.accessoryType = UITableViewCellAccessoryNone;
    if (ip.section == 0) {
        cell.textLabel.text = (ip.row == 0) ? @"＋ 新建分组" : @"移出分组";
        cell.textLabel.textColor = (ip.row == 0) ? [UIColor systemGreenColor] : [UIColor systemRedColor];
    } else {
        NSString *g = self.shown[ip.row];
        cell.textLabel.text = g;
        cell.textLabel.textColor = [UIColor labelColor];
        if (self.items.count > 1) {
            BOOL allIn = YES;
            for (id it in self.items) if (![[[WCFStore shared] groupOfItem:it] isEqualToString:g]) { allIn = NO; break; }
            if (allIn) cell.accessoryType = UITableViewCellAccessoryCheckmark;
        } else if ([g isEqualToString:[[WCFStore shared] groupOfItem:self.item]]) {
            cell.accessoryType = UITableViewCellAccessoryCheckmark;
        }
    }
    return cell;
}
- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    if (ip.section == 0) {
        if (ip.row == 0) [self createAndAssign];
        else [self assignTo:nil];
    } else {
        [self assignTo:self.shown[ip.row]];
    }
}
@end

static void WCFPresentVC(UIViewController *host, UIViewController *vc); // 定义在后面的动作段
static void WCFShowAssignSheet(UIViewController *host, id item, CGRect sourceRect, UIView *sourceView, void (^done)(void)) {
    WCFStore *st = [WCFStore shared];
    if (![st keyOfItem:item]) {
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"无法识别这条收藏" message:@"读不到它的本地编号，暂时不能归组。" preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [host presentViewController:ac animated:YES completion:nil];
        return;
    }
    WCFGroupPickerViewController *p = [WCFGroupPickerViewController new];
    p.item = item;
    p.done = done;
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:p];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    WCFPresentVC(host, nav);
}

static void WCFShowAssignSheetMulti(UIViewController *host, NSArray *items, void (^done)(void)) {
    if (!items.count) return;
    WCFGroupPickerViewController *p = [WCFGroupPickerViewController new];
    p.item = items.firstObject;
    p.items = items;
    p.done = done;
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:p];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    WCFPresentVC(host, nav);
}

#pragma mark - 原生收藏页集成（内省，不猜方法签名）

static __weak UIViewController *gFavVC = nil;

static UIView *WCFFindScrollView(UIView *root) {
    UIView *best = nil; CGFloat bestArea = 0;
    NSMutableArray *stack = [NSMutableArray arrayWithObject:root];
    while (stack.count) {
        UIView *v = stack.lastObject; [stack removeLastObject];
        // 跳过我们自己的视图（分组栏/分组覆盖列表）和不可见视图，只认微信原生的列表
        if ([v.accessibilityIdentifier isEqualToString:@"WCFOverlayTable"] ||
            [v.accessibilityIdentifier isEqualToString:@"WCFChipScroll"] ||
            [NSStringFromClass([v class]) isEqualToString:@"WCFChipBar"]) continue;
        if (v.hidden || v.alpha < 0.01) continue;
        if ([v isKindOfClass:[UITableView class]] || [v isKindOfClass:[UICollectionView class]]) {
            CGFloat a = v.bounds.size.width * v.bounds.size.height;
            if (a > bestArea) { bestArea = a; best = v; }
        }
        for (UIView *sub in v.subviews) [stack addObject:sub];
    }
    return best;
}

static BOOL WCFIsFavItem(id o) {
    if (!o) return NO;
    NSString *cn = NSStringFromClass([o class]);
    // 必须严格：FavoritesItemData 类名也含 "FavoritesItem"，混进来会定位错位（点哪条都开第一条的元凶之一）
    return [cn isEqualToString:@"FavoritesItem"] ||
           ([cn containsString:@"FavoritesItem"] && ![cn containsString:@"Data"]);
}

// 遍历 obj 及其父类的全部 ivar（class_copyIvarList 只给当前类，要逐层走）
static void WCFEnumerateIvars(id obj, void (^block)(const char *name, BOOL *stop)) {
    Class cls = [obj class];
    for (int depth = 0; cls && depth < 8; depth++, cls = class_getSuperclass(cls)) {
        unsigned int cnt = 0;
        Ivar *ivs = class_copyIvarList(cls, &cnt);
        BOOL stop = NO;
        for (unsigned int i = 0; i < cnt && !stop; i++) {
            const char *nm = ivar_getName(ivs[i]);
            if (nm) block(nm, &stop);
        }
        if (ivs) free(ivs);
        if (stop) break;
        if (cls == [NSObject class] || cls == [UIViewController class]) break;
    }
}

// 从收藏页 VC 里找数据控制器（ivar 名/类名含 DataController 的对象）
static id WCFDataControllerOf(UIViewController *vc) {
    @try {
        __block id found = nil;
        WCFEnumerateIvars(vc, ^(const char *name, BOOL *stop) {
            id v = WCFIvar(vc, name);
            if (v && [NSStringFromClass([v class]) containsString:@"DataController"]) { found = v; *stop = YES; }
        });
        return found;
    } @catch (__unused id e) { return nil; }
}

// 在任意对象里找收藏数组：返回 @[ @[item...], ... ]（按分区分好的二维数组），找不到返回 nil
static NSArray *WCFSectionsFromObject(id obj) {
    if (!obj) return nil;
    @try {
        // 收集所有候选数组，取元素最多的那个——真正的收藏数组一定是最大的，
        // 取第一个命中的小数组（比如某条收藏的 dataList）会定位到错的位置
        __block NSArray *best = nil;
        __block NSInteger bestCount = 0;
        WCFEnumerateIvars(obj, ^(const char *name, BOOL *stop) {
            id v = WCFIvar(obj, name);
            if (![v isKindOfClass:[NSArray class]] || ![(NSArray *)v count]) return;
            id first = [(NSArray *)v firstObject];
            if (WCFIsFavItem(first)) {
                if ((NSInteger)[(NSArray *)v count] > bestCount) {
                    bestCount = (NSInteger)[(NSArray *)v count];
                    best = @[(NSArray *)v];
                }
            } else if ([first isKindOfClass:[NSArray class]]) {
                BOOL ok = YES; NSInteger total = 0;
                for (id sub in (NSArray *)v) {
                    if (![sub isKindOfClass:[NSArray class]]) { ok = NO; break; }
                    total += [(NSArray *)sub count];
                    if ([(NSArray *)sub count] && !WCFIsFavItem([(NSArray *)sub firstObject])) { ok = NO; break; }
                }
                if (ok && total > bestCount) { bestCount = total; best = (NSArray *)v; }
            }
        });
        return best;
    } @catch (__unused id e) { return nil; }
}

static NSArray *WCFNativeSections(UIViewController *favVC) {
    NSArray *s = WCFSectionsFromObject(WCFDataControllerOf(favVC));
    if (s) return s;
    s = WCFSectionsFromObject(favVC);
    if (s) return s;
    NSArray *all = WCFFetchAllFavorites();
    return all.count ? @[all] : @[];
}

// 找原生列表视图：和 WCFFindScrollView 一样跳过我们自己的视图，但包括被隐藏的（v3 里原生列表被我们藏起来了）
static UIView *WCFNativeListView(UIView *root) {
    UIView *best = nil; CGFloat bestArea = 0;
    NSMutableArray *stack = [NSMutableArray arrayWithObject:root];
    while (stack.count) {
        UIView *v = stack.lastObject; [stack removeLastObject];
        if ([v.accessibilityIdentifier isEqualToString:@"WCFOverlayTable"] ||
            [v.accessibilityIdentifier isEqualToString:@"WCFChipScroll"] ||
            [NSStringFromClass([v class]) isEqualToString:@"WCFChipBar"]) continue;
        if ([v isKindOfClass:[UITableView class]] || [v isKindOfClass:[UICollectionView class]]) {
            CGFloat a = v.bounds.size.width * v.bounds.size.height;
            if (a > bestArea) { bestArea = a; best = v; }
        }
        for (UIView *sub in v.subviews) [stack addObject:sub];
    }
    return best;
}

// 原生列表当前用的收藏数组（8.0.81: 数据控制器 m_arrFavItem，顺序就是原生显示顺序）
static NSArray *WCFNativeOrderItems(UIViewController *favVC) {
    if (!favVC) return nil;
    UIView *list = WCFNativeListView(favVC.view);
    id dc = nil;
    if ([list isKindOfClass:[UITableView class]]) dc = [(UITableView *)list dataSource];
    if (!dc) dc = WCFDataControllerOf(favVC);
    id arr = dc ? WCFIvar(dc, "m_arrFavItem") : nil;
    if ([arr isKindOfClass:[NSArray class]] && [(NSArray *)arr count]) return arr;
    return nil;
}

// 直接打开某条收藏。
// 8.0.81 的真实结构（诊断实测）：原生列表是「每个收藏占一个 section、section 里只有 1 行」的卡片列表，
// 条目顺序就是数据控制器 m_arrFavItem 的顺序。所以目标位置 = (section=条目在数组中的下标, row=0)，
// 再调用原生列表 delegate（数据控制器自己）的点选方法，和用户真实点击走同一条路径。
static BOOL WCFOpenItemNatively(UIViewController *favVC, id item) {
    @try {
        if (!favVC || !item) return NO;
        UIView *list = WCFNativeListView(favVC.view);
        if (![list isKindOfClass:[UITableView class]]) return NO;
        UITableView *tv = (UITableView *)list;

        NSArray *order = WCFNativeOrderItems(favVC);
        if (order) {
            NSString *key = [[WCFStore shared] keyOfItem:item];
            NSInteger idx = -1;
            for (NSInteger i = 0; i < (NSInteger)order.count; i++) {
                if (order[i] == item) { idx = i; break; }
            }
            if (idx < 0 && key) {
                for (NSInteger i = 0; i < (NSInteger)order.count; i++) {
                    if ([[[WCFStore shared] keyOfItem:order[i]] isEqualToString:key]) { idx = i; break; }
                }
            }
            if (idx < 0) return NO;
            NSIndexPath *target = [NSIndexPath indexPathForRow:0 inSection:idx];
            // 用数据源自报的分区/行数校验，超范围绝不乱点
            id ds = tv.dataSource;
            if (ds) {
                if ([ds respondsToSelector:@selector(numberOfSectionsInTableView:)] &&
                    idx >= [ds numberOfSectionsInTableView:tv]) return NO;
                if ([ds tableView:tv numberOfRowsInSection:idx] < 1) return NO;
            }
            id del = tv.delegate;
            if ([del respondsToSelector:@selector(tableView:didSelectRowAtIndexPath:)]) {
                [del tableView:tv didSelectRowAtIndexPath:target];
                return YES;
            }
            // 兜底：收藏页 VC 自己的行点选入口
            SEL sel = NSSelectorFromString(@"onSelectRowAtIndexPath:");
            if ([favVC respondsToSelector:sel]) {
                ((void (*)(id, SEL, id))objc_msgSend)(favVC, sel, target);
                return YES;
            }
            return NO;
        }

        // 没有 m_arrFavItem 的其它版本：退回通用定位（控制器数组三重匹配 + 范围校验）
        id dc = WCFDataControllerOf(favVC);
        NSArray *sections = WCFSectionsFromObject(dc) ?: WCFSectionsFromObject(favVC);
        if (!sections) return NO;
        NSString *key = [[WCFStore shared] keyOfItem:item];
        unsigned long long et = WCFItemTime(item);
        long tp = WCFItemType(item);
        NSIndexPath *target = nil;
        for (NSInteger s = 0; s < (NSInteger)sections.count && !target; s++) {
            NSArray *arr = sections[s];
            for (NSInteger rI = 0; rI < (NSInteger)arr.count; rI++) {
                if (arr[rI] == item) { target = [NSIndexPath indexPathForRow:rI inSection:s]; break; }
            }
        }
        if (!target && key) {
            for (NSInteger s = 0; s < (NSInteger)sections.count && !target; s++) {
                NSArray *arr = sections[s];
                for (NSInteger rI = 0; rI < (NSInteger)arr.count; rI++) {
                    if ([[[WCFStore shared] keyOfItem:arr[rI]] isEqualToString:key]) { target = [NSIndexPath indexPathForRow:rI inSection:s]; break; }
                }
            }
        }
        if (!target && et) {
            for (NSInteger s = 0; s < (NSInteger)sections.count && !target; s++) {
                NSArray *arr = sections[s];
                for (NSInteger rI = 0; rI < (NSInteger)arr.count; rI++) {
                    if (WCFItemTime(arr[rI]) == et && WCFItemType(arr[rI]) == tp) { target = [NSIndexPath indexPathForRow:rI inSection:s]; break; }
                }
            }
        }
        if (!target) return NO;
        id del = tv.delegate;
        if ([del respondsToSelector:@selector(tableView:didSelectRowAtIndexPath:)]) {
            [del tableView:tv didSelectRowAtIndexPath:target];
            return YES;
        }
        return NO;
    } @catch (__unused id e) {
        return NO;
    }
}

// 原生列表长按 -> 归组菜单
@interface WCFNativeHandler : NSObject <UIGestureRecognizerDelegate>
+ (instancetype)shared;
- (void)onLongPress:(UILongPressGestureRecognizer *)g;
@end
@implementation WCFNativeHandler
+ (instancetype)shared { static WCFNativeHandler *s; static dispatch_once_t o; dispatch_once(&o, ^{ s = [WCFNativeHandler new]; }); return s; }
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gr shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other { return YES; }
- (void)onLongPress:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    @try {
        UIView *scroll = g.view;
        UIViewController *vc = gFavVC;
        if (!vc) return;
        CGPoint p = [g locationInView:scroll];
        NSIndexPath *ip = nil;
        CGRect cellRect = CGRectZero;
        if ([scroll isKindOfClass:[UITableView class]]) {
            UITableView *tv = (UITableView *)scroll;
            ip = [tv indexPathForRowAtPoint:p];
            if (ip) cellRect = [tv rectForRowAtIndexPath:ip];
        } else if ([scroll isKindOfClass:[UICollectionView class]]) {
            UICollectionView *cv = (UICollectionView *)scroll;
            ip = [cv indexPathForItemAtPoint:p];
            if (ip) {
                UICollectionViewLayoutAttributes *at = [cv layoutAttributesForItemAtIndexPath:ip];
                cellRect = at ? at.frame : CGRectMake(p.x, p.y, 1, 1);
            }
        }
        if (!ip) return;
        NSArray *sections = WCFNativeSections(vc);
        if (ip.section >= (NSInteger)sections.count) return;
        NSArray *rows = sections[ip.section];
        if (ip.row >= (NSInteger)rows.count) return;
        id item = rows[ip.row];
        if (!WCFIsFavItem(item)) return;
        WCFShowAssignSheet(vc, item, cellRect, scroll, nil);
    } @catch (__unused id e) {}
}
@end

static const void *kWCFInstalledKey = &kWCFInstalledKey;
static void WCFInstallNativeHooks(UIViewController *vc) {
    @try {
        gFavVC = vc;
        UIView *scroll = WCFNativeListView(vc.view);
        if (!scroll) return;
        if (objc_getAssociatedObject(scroll, kWCFInstalledKey)) return;
        UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:[WCFNativeHandler shared] action:@selector(onLongPress:)];
        lp.minimumPressDuration = 0.8;
        lp.cancelsTouchesInView = YES;
        lp.delegate = [WCFNativeHandler shared];
        [scroll addGestureRecognizer:lp];
        objc_setAssociatedObject(scroll, kWCFInstalledKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } @catch (__unused id e) {}
}


#pragma mark - 原生动作（删除/置顶/星标/转发/标签）——运行时按方法名解析，不猜签名

static BOOL gMultiSelect = NO;                 // 多选模式开关（底栏「多选」进入）
static NSTimeInterval gSuppressSelectUntil = 0;    // 系统长按菜单动作点按后，忽略卡片点按到这个时间点
static NSMutableSet *gSelectedKeys = nil;      // 多选已选条目的 key 集合

static UIViewController *WCFTopPresenter(UIViewController *host) {
    UIViewController *p = host;
    while (p.presentedViewController) p = p.presentedViewController;
    return p;
}
static void WCFPresentVC(UIViewController *host, UIViewController *vc) {
    if (!host || !vc) return;
    @try { [WCFTopPresenter(host) presentViewController:vc animated:YES completion:nil]; } @catch (__unused id e) {}
}
static void WCFPresentSheet(UIViewController *host, UIAlertController *ac) {
    if (!host) return;
    if (ac.preferredStyle == UIAlertControllerStyleActionSheet && ac.popoverPresentationController) {
        ac.popoverPresentationController.sourceView = host.view;
        ac.popoverPresentationController.sourceRect = CGRectMake(host.view.bounds.size.width / 2, host.view.bounds.size.height / 2, 1, 1);
    }
    WCFPresentVC(host, ac);
}
static void WCFToast(UIViewController *host, NSString *title, NSString *msg) {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:title message:msg preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    WCFPresentSheet(host, ac);
}

static id WCFFavMgr(void) {
    Class svcCls = NSClassFromString(@"MMServiceCenter");
    id center = nil;
    for (NSString *name in @[@"defaultCenter", @"sharedInstance", @"defaultServiceCenter"]) {
        SEL sel = NSSelectorFromString(name);
        if ([(id)svcCls respondsToSelector:sel]) { center = WCFMsg(svcCls, sel); if (center) break; }
    }
    if (!center) return nil;
    return WCFMsgArg(center, NSSelectorFromString(@"getService:"), NSClassFromString(@"FavoritesMgr"));
}

// 按 localId 取回条目（验证置顶/星标是否真的生效用）
static id WCFFavItemByLocalId(unsigned long localId) {
    id mgr = WCFFavMgr();
    SEL s = NSSelectorFromString(@"getFavoritesItemByLocalId:");
    if (!mgr || ![mgr respondsToSelector:s]) return nil;
    @try { return ((id (*)(id, SEL, unsigned long))objc_msgSend)(mgr, s, localId); } @catch (__unused id e) { return nil; }
}

static NSInteger WCFIndexInNativeArray(UIViewController *vc, id item) {
    id dc = WCFDataControllerOf(vc);
    id arr = dc ? WCFIvar(dc, "m_arrFavItem") : nil;
    if ([arr isKindOfClass:[NSArray class]]) {
        NSUInteger i = [(NSArray *)arr indexOfObjectIdenticalTo:item];
        if (i != NSNotFound) return (NSInteger)i;
        NSString *key = [[WCFStore shared] keyOfItem:item];
        if (key) {
            NSUInteger j = 0;
            for (id it in (NSArray *)arr) {
                if ([[[WCFStore shared] keyOfItem:it] isEqualToString:key]) return (NSInteger)j;
                j++;
            }
        }
    }
    return -1;
}

// 调原生自己的上下文菜单（发送/标签/置顶/删除全在里面）——转发/标签接不上时的兜底
static BOOL WCFShowNativeContext(UIViewController *host, id item) {
    SEL sel = NSSelectorFromString(@"onShowFavContext:DataItem:NeedReport:FromScene:FavIndex:SearchText:");
    if (!host || ![host respondsToSelector:sel]) return NO;
    NSInteger idx = WCFIndexInNativeArray(host, item);
    @try {
        ((void (*)(id, SEL, id, id, BOOL, NSInteger, NSInteger, id))objc_msgSend)(host, sel, item, nil, NO, 0, idx, nil);
        return YES;
    } @catch (__unused id e) { return NO; }
}

static BOOL WCFPerformDelete(UIViewController *host, id item) {
    id mgr = WCFFavMgr();
    if (mgr) {
        SEL s = NSSelectorFromString(@"delFavoritesItem:");
        if ([mgr respondsToSelector:s]) {
            @try { ((void (*)(id, SEL, id))objc_msgSend)(mgr, s, item); return YES; } @catch (__unused id e) {}
        }
        SEL s2 = NSSelectorFromString(@"delFavoritesItemByFavId:");
        if ([mgr respondsToSelector:s2]) {
            unsigned long favId = WCFIvarULong(item, "_favId");
            @try { ((void (*)(id, SEL, id))objc_msgSend)(mgr, s2, @(favId)); return YES; } @catch (__unused id e) {}
        }
    }
    // 兜底：走数据控制器自己的 commitEditingStyle 删除路径（原生左滑删除就是这条）
    id dc = WCFDataControllerOf(host);
    UIView *list = WCFNativeListView(host.view);
    SEL cs = NSSelectorFromString(@"tableView:commitEditingStyle:forRowAtIndexPath:");
    NSInteger idx = WCFIndexInNativeArray(host, item);
    if (dc && [list isKindOfClass:[UITableView class]] && idx >= 0 && [dc respondsToSelector:cs]) {
        @try {
            ((void (*)(id, SEL, id, NSInteger, id))objc_msgSend)(dc, cs, list, (NSInteger)1, [NSIndexPath indexPathForRow:0 inSection:(NSUInteger)idx]);
            return YES;
        } @catch (__unused id e) {}
    }
    return NO;
}

// 批量删除：delFavoritesItems:（一次传数组）
static BOOL WCFPerformDeleteItems(UIViewController *host, NSArray *items) {
    id mgr = WCFFavMgr();
    SEL s = NSSelectorFromString(@"delFavoritesItems:");
    if (mgr && [mgr respondsToSelector:s]) {
        @try { ((void (*)(id, SEL, id))objc_msgSend)(mgr, s, items); return YES; } @catch (__unused id e) {}
    }
    BOOL ok = YES;
    for (id it in items) if (!WCFPerformDelete(host, it)) ok = NO;
    return ok;
}

static void WCFDeleteItemNative(UIViewController *host, id item, void (^done)(void)) {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"删除这条收藏？" message:@"将调用微信原生删除，删后无法恢复。" preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [ac addAction:[UIAlertAction actionWithTitle:@"删除" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        NSString *key = [[WCFStore shared] keyOfItem:item];
        BOOL called = WCFPerformDelete(host, item);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.7 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            BOOL gone = YES;
            if (key) {
                for (id it in WCFFetchAllFavorites()) if ([[[WCFStore shared] keyOfItem:it] isEqualToString:key]) { gone = NO; break; }
            }
            if (called && gone) {
                if (key) { [[[WCFStore shared] map] removeObjectForKey:key]; [[WCFStore shared] save]; }
                if (done) done();
            } else {
                WCFToast(host, @"删除没成功", @"原生删除方法没对上。这版诊断里附了收藏管理器的完整方法清单，导出发我，我按真实方法名修准。");
            }
        });
    }]];
    WCFPresentSheet(host, ac);
}

// 置顶：真实方法 pinTopFavoritesItem: / cancelPinTopFavoritesItem:（各 1 个参数，传条目）
static BOOL WCFPerformPin(UIViewController *host, id item, BOOL wantPin) {
    id mgr = WCFFavMgr();
    SEL s = NSSelectorFromString(wantPin ? @"pinTopFavoritesItem:" : @"cancelPinTopFavoritesItem:");
    if (mgr && [mgr respondsToSelector:s]) {
        @try { ((void (*)(id, SEL, id))objc_msgSend)(mgr, s, item); return YES; } @catch (__unused id e) { return NO; }
    }
    return NO;
}

// 星标：FavoritesMgr 没有直接的星标 setter；做法是写条目的 _starType 字段再调 updateFavoritesItem: 落盘
static BOOL WCFSetPinTopTimestamp(id item, unsigned int v) {
    Ivar iv = class_getInstanceVariable([item class], "_pinTopTimestamp");
    if (!iv) return NO;
    ptrdiff_t off = ivar_getOffset(iv);
    *(unsigned int *)((char *)(__bridge void *)item + off) = v;
    return YES;
}
static void WCFSetUpdateTime(id item, unsigned long long v) {
    Ivar iv = class_getInstanceVariable([item class], "_updateTime");
    if (!iv) return;
    const char *t = ivar_getTypeEncoding(iv);
    ptrdiff_t off = ivar_getOffset(iv);
    if (t[0] == 'I') *(unsigned int *)((char *)(__bridge void *)item + off) = (unsigned int)v;
    else if (t[0] == 'Q' || t[0] == 'L') *(unsigned long long *)((char *)(__bridge void *)item + off) = v;
}
static BOOL WCFSetIvar(id obj, const char *name, id value) {
    if (!obj || !name) return NO;
    Ivar iv = class_getInstanceVariable([obj class], name);
    if (!iv) return NO;
    if (ivar_getTypeEncoding(iv)[0] != '@') return NO;
    @try { object_setIvar(obj, iv, value); return YES; } @catch (__unused id e) { return NO; }
}
static BOOL WCFSetStarType(id item, unsigned int v) {
    Ivar iv = class_getInstanceVariable([item class], "_starType");
    if (!iv) return NO;
    ptrdiff_t off = ivar_getOffset(iv);
    *(unsigned int *)((char *)(__bridge void *)item + off) = v;
    return YES;
}
static BOOL WCFPerformStar(UIViewController *host, id item, BOOL wantStar) {
    if (!WCFSetStarType(item, wantStar ? 1 : 0)) return NO;
    id mgr = WCFFavMgr();
    SEL s = NSSelectorFromString(@"updateFavoritesItem:");
    if (mgr && [mgr respondsToSelector:s]) {
        // updateFavoritesItem: 会顺手把 _updateTime 刷成现在，列表就把这条顶到最上面；
        // 星标/取消星标不该动位置，存完立刻把时间写回去
        unsigned long long oldUT = WCFIvarULong(item, "_updateTime");
        @try { ((void (*)(id, SEL, id))objc_msgSend)(mgr, s, item); } @catch (__unused id e) { return NO; }
        WCFSetUpdateTime(item, oldUT);
        return YES;
    }
    return NO;
}
// 本地置顶兜底：直接写 _pinTopTimestamp 再存盘（服务端那路 3 秒没落下来时用）
static BOOL WCFPerformPinLocal(UIViewController *host, id item, BOOL wantPin) {
    unsigned int ts = wantPin ? (unsigned int)[[NSDate date] timeIntervalSince1970] : 0;
    if (!WCFSetPinTopTimestamp(item, ts)) return NO;
    id mgr = WCFFavMgr();
    SEL s = NSSelectorFromString(@"updateFavoritesItem:");
    if (mgr && [mgr respondsToSelector:s]) {
        unsigned long long oldUT = WCFIvarULong(item, "_updateTime");
        @try { ((void (*)(id, SEL, id))objc_msgSend)(mgr, s, item); } @catch (__unused id e) { return NO; }
        WCFSetUpdateTime(item, oldUT);
        return YES;
    }
    return NO;
}
static void WCFTogglePinNative(UIViewController *host, id item, void (^done)(void)) {
    BOOL wantPin = WCFIvarULong(item, "_pinTopTimestamp") == 0;
    BOOL called = WCFPerformPin(host, item, wantPin);
    unsigned long lid = WCFIvarULong(item, "_localId");
    // 置顶是服务端同步的，0.6 秒可能还没回来：0.6/1.5/3 秒各核对一次
    __block int tries = 0;
    __block void (^check)(void);
    check = ^{
        tries++;
        id fresh = WCFFavItemByLocalId(lid) ?: item;
        BOOL nowPinned = WCFIvarULong(fresh, "_pinTopTimestamp") > 0;
        if (called && nowPinned == wantPin) { check = nil; if (done) done(); return; }
        if (tries < 3) {
            double wait = (tries == 1) ? 0.9 : 1.5;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wait * NSEC_PER_SEC)), dispatch_get_main_queue(), check);
            return;
        }
        // 三次都没落下来：本地直接写时间戳再存一次，保证置顶能显示
        if (WCFPerformPinLocal(host, item, wantPin)) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                id fresh2 = WCFFavItemByLocalId(lid) ?: item;
                BOOL nowPinned2 = WCFIvarULong(fresh2, "_pinTopTimestamp") > 0;
                check = nil;
                if (nowPinned2 == wantPin) { if (done) done(); }
                else WCFToast(host, wantPin ? @"置顶没成功" : @"取消置顶没成功", @"原生置顶调用没生效，导出一份新诊断发我，我再修。");
            });
            return;
        }
        check = nil;
        WCFToast(host, wantPin ? @"置顶没成功" : @"取消置顶没成功", @"原生置顶调用没生效，导出一份新诊断发我，我再修。");
    };
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), check);
}
static void WCFToggleStarNative(UIViewController *host, id item, void (^done)(void)) {
    BOOL wantStar = WCFIvarULong(item, "_starType") == 0;
    BOOL called = WCFPerformStar(host, item, wantStar);
    unsigned long lid = WCFIvarULong(item, "_localId");
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        id fresh = WCFFavItemByLocalId(lid) ?: item;
        BOOL nowStar = WCFIvarULong(fresh, "_starType") > 0;
        if (called && nowStar == wantStar) { if (done) done(); }
        else WCFToast(host, wantStar ? @"星标没成功" : @"取消星标没成功", @"星标写盘没生效，导出一份新诊断发我，我再修。");
    });
}

// 一键发送：先把转发要的状态填好，再调转发页。
// 3.7.6 的教训：直接触发菜单项 onMenuItemSelected 会走错——点按落到下面的卡片上，打开了笔记。
// 诊断实测：forwardLogic.m_forwardingItems 就是原生菜单点“发送”时填的待发条目，平时是 nil；
// 把它填上再调 getFavForawrdViewController，返回的选人页就是有内容的。接不住就退回原生菜单。
// 转发页验类名：详情页/笔记页/收藏页本身都不是选人页
static BOOL WCFIsWrongForwardVC(UIViewController *fv) {
    NSMutableArray *names = [NSMutableArray arrayWithObject:NSStringFromClass([fv class])];
    if ([fv isKindOfClass:[UINavigationController class]]) {
        UIViewController *top = [(UINavigationController *)fv topViewController];
        if (top) [names addObject:NSStringFromClass([top class])];
    }
    for (NSString *cn in names) {
        NSString *low = [cn lowercaseString];
        if ([low containsString:@"detail"] || [low containsString:@"wenote"] || [low isEqualToString:@"myfavoritesviewcontroller"]) return YES;
    }
    return NO;
}

// 一键发送（3.7.6 的路子，配上 3.7.9 的点按抑制）：先弹原生菜单（状态由微信自己填），
// 菜单建好后触发里面“发送给朋友”那一项，走微信自己的菜单回调打开选人页。
// 3.7.8/3.7.9 直接调 getFavForawrdViewController 拿到的就是详情页，这条路不再走。
// 触发失败也不怕：原生菜单已经弹出来了，用户再点一次发送就是原来的两步流程。
static void WCFTriggerMenuSendItem(UIViewController *host) {
    id menuCtl = nil;
    SEL gs = NSSelectorFromString(@"favMenuController");
    if (host && [host respondsToSelector:gs]) {
        @try { menuCtl = WCFMsg(host, gs); } @catch (__unused id e) {}
    }
    if (!menuCtl) return;
    SEL cs = NSSelectorFromString(@"currentMenuItems");
    NSArray *items = nil;
    if ([menuCtl respondsToSelector:cs]) {
        @try { items = WCFMsg(menuCtl, cs); } @catch (__unused id e) {}
    }
    if (![items isKindOfClass:[NSArray class]] || !items.count) return;
    id target = nil;
    for (id mi in items) {
        NSString *t = nil;
        @try { t = WCFKeyStr(mi, @"title"); } @catch (__unused id e) {}
        if (!t.length) @try { t = WCFIvarStr(mi, "m_title"); } @catch (__unused id e) {}
        if (!t.length) @try { t = WCFIvarStr(mi, "_title"); } @catch (__unused id e) {}
        if (t && [t containsString:@"发送给朋友"]) { target = mi; break; }
    }
    if (!target) return;
    id itemView = nil;
    SEL mv = NSSelectorFromString(@"menuView");
    if ([menuCtl respondsToSelector:mv]) {
        @try { itemView = WCFMsg(menuCtl, mv); } @catch (__unused id e) {}
    }
    SEL sel = NSSelectorFromString(@"onMenuItemSelected:itemView:");
    if ([menuCtl respondsToSelector:sel]) {
        @try { ((void (*)(id, SEL, id, id))objc_msgSend)(menuCtl, sel, target, itemView); } @catch (__unused id e) {}
    }
}

// 选人页是否已弹出来（沿 presented 链找 SessionSelectController / 选联系人页）
static BOOL WCFIsPickerVisible(UIViewController *host) {
    UIViewController *vc = host.presentedViewController;
    while (vc) {
        NSString *cn = [NSStringFromClass([vc class]) lowercaseString];
        if ([cn containsString:@"selectcontact"] || [cn containsString:@"sessionselect"] || [cn containsString:@"contactselect"]) return YES;
        if ([vc isKindOfClass:[UINavigationController class]]) {
            UIViewController *top = [(UINavigationController *)vc topViewController];
            if (top) {
                NSString *tn = [NSStringFromClass([top class]) lowercaseString];
                if ([tn containsString:@"selectcontact"] || [tn containsString:@"sessionselect"] || [tn containsString:@"contactselect"]) return YES;
            }
        }
        vc = vc.presentedViewController;
    }
    return NO;
}

// 某一步调错了、弹出来的是详情页/笔记页：把它关掉再试下一个入口
static void WCFDismissWrongPresented(UIViewController *host) {
    UIViewController *vc = host.presentedViewController;
    if (vc) {
        NSString *cn = [NSStringFromClass([vc class]) lowercaseString];
        BOOL wrong = [cn containsString:@"detail"] || [cn containsString:@"wenote"];
        if (!wrong && [vc isKindOfClass:[UINavigationController class]]) {
            UIViewController *top = [(UINavigationController *)vc topViewController];
            if (top) {
                NSString *tn = [NSStringFromClass([top class]) lowercaseString];
                wrong = [tn containsString:@"detail"] || [tn containsString:@"wenote"];
            }
        }
        if (wrong) {
            @try { [vc dismissViewControllerAnimated:NO completion:nil]; } @catch (__unused id e) {}
        }
    }
    UINavigationController *nav = host.navigationController;
    if (nav) {
        UIViewController *top = nav.topViewController;
        if (top && top != host) {
            NSString *tn = [NSStringFromClass([top class]) lowercaseString];
            if ([tn containsString:@"detail"] || [tn containsString:@"wenote"]) {
                @try { [nav popViewControllerAnimated:NO]; } @catch (__unused id e) {}
            }
        }
    }
}

// 一键发送：按顺序试三个入口，每试一个就验一次（选人页出来了就收工，出来的是详情页就关掉试下一个）
// step 0 = 收藏页 forwardItem:（页面级入口，原生菜单的发送大概率就是调它）
// step 1 = forwardLogic ForwardFavItem: / step 2 = ForwardFavItemList: / step 3 = 兜底原生菜单（两步）
static void WCFTryForwardStep(UIViewController *host, id item, id fwdLogic, NSInteger step) {
    if (step == 0) {
        SEL s = NSSelectorFromString(@"forwardItem:");
        if ([host respondsToSelector:s]) {
            @try { ((void (*)(id, SEL, id))objc_msgSend)(host, s, item); } @catch (__unused id e) {}
        } else { step = 1; }
    }
    if (step == 1) {
        SEL s = NSSelectorFromString(@"ForwardFavItem:");
        if (fwdLogic && [fwdLogic respondsToSelector:s]) {
            @try { ((void (*)(id, SEL, id))objc_msgSend)(fwdLogic, s, item); } @catch (__unused id e) {}
        } else { step = 2; }
    }
    if (step == 2) {
        SEL s = NSSelectorFromString(@"ForwardFavItemList:");
        if (fwdLogic && [fwdLogic respondsToSelector:s]) {
            @try { ((void (*)(id, SEL, id))objc_msgSend)(fwdLogic, s, @[item]); } @catch (__unused id e) {}
        } else { step = 3; }
    }
    if (step >= 3) { WCFShowNativeContext(host, item); return; }
    __weak typeof(host) wh = host;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIViewController *h = wh;
        if (!h) return;
        if (WCFIsPickerVisible(h)) return;
        WCFDismissWrongPresented(h);
        WCFTryForwardStep(h, item, fwdLogic, step + 1);
    });
}

static void WCFForwardItemNative(UIViewController *host, id item) {
    if (WCFIndexInNativeArray(host, item) < 0) {
        WCFToast(host, @"发送没接上", @"这条收藏在原生列表里定位不到，没法调原生菜单。导出一份新诊断发我。");
        return;
    }
    // 先看这条能不能转发，不能就直接走原生菜单
    SEL canSel = NSSelectorFromString(@"canBeForward");
    if ([item respondsToSelector:canSel]) {
        BOOL canFwd = YES;
        @try { canFwd = ((BOOL (*)(id, SEL))objc_msgSend)(item, canSel); } @catch (__unused id e) {}
        if (!canFwd) { WCFShowNativeContext(host, item); return; }
    }
    // 置 isFromFavToChat = YES（原生菜单那条路大概率会置这个标记）
    SEL setFlag = NSSelectorFromString(@"setIsFromFavToChat:");
    if ([item respondsToSelector:setFlag]) {
        @try { ((void (*)(id, SEL, BOOL))objc_msgSend)(item, setFlag, YES); } @catch (__unused id e) {}
    }
    id mgr = WCFFavMgr();
    id fwdLogic = (mgr && [mgr respondsToSelector:NSSelectorFromString(@"forwardLogic")]) ? WCFMsg(mgr, NSSelectorFromString(@"forwardLogic")) : nil;
    // m_forwardingItems 先填上（无害，入口自己也可能填）；m_forwardingDataWraps 不填——
    // 它的类型未知（推测是 FavDataItemWrap），填错类型反而可能让转发逻辑崩掉
    if (fwdLogic) WCFSetIvar(fwdLogic, "m_forwardingItems", @[item]);
    WCFTryForwardStep(host, item, fwdLogic, 0);
}

static void WCFEditTagNative(UIViewController *host, id item) {
    for (NSString *cn in @[@"FavTagEditViewController", @"FavoritesTagEditViewController", @"FavTagsEditViewController", @"MMFavTagEditViewController", @"FavoriteTagEditViewController"]) {
        Class c = NSClassFromString(cn);
        if (!c) continue;
        @try {
            id vc = [c new];
            if (![vc isKindOfClass:[UIViewController class]]) continue;
            for (NSString *setter in @[@"setFavItem:", @"setItem:", @"setFavoritesItem:", @"setFavItems:", @"setItems:"]) {
                SEL ss = NSSelectorFromString(setter);
                if ([vc respondsToSelector:ss]) {
                    id arg = [setter containsString:@"Items"] ? @[item] : item;
                    ((void (*)(id, SEL, id))objc_msgSend)(vc, ss, arg);
                    break;
                }
            }
            UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:(UIViewController *)vc];
            WCFPresentVC(host, nav);
            return;
        } @catch (__unused id e) {}
    }
    if (!WCFShowNativeContext(host, item))
        WCFToast(host, @"编辑标签没接上", @"原生标签页没找到。导出一份新诊断发我，我按真实类名修准。");
}

static NSString *WCFFormatSize(unsigned long long bytes) {
    if (bytes >= 1000000000ULL) return [NSString stringWithFormat:@"%.1f GB", bytes / 1000000000.0];
    if (bytes >= 1000000ULL) return [NSString stringWithFormat:@"%.0f MB", bytes / 1000000.0];
    if (bytes >= 1000ULL) return [NSString stringWithFormat:@"%.0f KB", bytes / 1000.0];
    return @"0 KB";
}
static NSString *WCFCapacityText(void) {
    id mgr = WCFFavMgr();
    if (mgr) {
        SEL s = NSSelectorFromString(@"getUsedCapacity");
        if ([mgr respondsToSelector:s]) {
            @try {
                NSMethodSignature *sig = [mgr methodSignatureForSelector:s];
                const char *rt = sig ? [sig methodReturnType] : NULL;
                unsigned long long used = 0;
                if (rt && rt[0] == '@') {
                    NSNumber *n = ((id (*)(id, SEL))objc_msgSend)(mgr, s);
                    used = n ? [n unsignedLongLongValue] : 0;
                } else if (rt && strchr("QqIiLl", rt[0])) {
                    used = ((unsigned long long (*)(id, SEL))objc_msgSend)(mgr, s);
                }
                if (used > 0) return WCFFormatSize(used);
            } @catch (__unused id e) {}
        }
    }
    unsigned long long total = 0;
    for (id item in WCFFetchAllFavorites()) total += WCFIvarULong(item, "_totalDataSize");
    return WCFFormatSize(total);
}

#pragma mark - 收藏页内嵌分组（v2：直接在原生收藏页里分组，像主页聊天分组一样）

static NSString *gFilter = nil; // nil=全部，@""=未分组，其它=分组名
static NSString *gQuery = nil;  // 搜索关键词（顶部搜索框输入）
static NSString *gTypeFilter = nil; // nil=全部类型，star/note/media/loc/file/chat（顶部类型标签）
static CGFloat gCardY = 188; // 第一张卡在 host 坐标系里的 Y（ApplyFilterUI 按实测基准写入，LayoutTopViews 用）
static const void *kBarKey = &kBarKey;
static const void *kOrigFrameKey = &kOrigFrameKey;
static const void *kOverlayKey = &kOverlayKey;
static const void *kSearchKey = &kSearchKey;
static const void *kTabsKey = &kTabsKey;
static const CGFloat kBarH = 46;

// 类型标签匹配（和原生顶部标签一致：星标/笔记/图片与视频/位置/文件/聊天记录）
static BOOL WCFItemMatchesType(id item, NSString *tf) {
    if (!tf) return YES;
    long t = WCFItemType(item);
    if ([tf isEqualToString:@"star"]) return WCFItemStarred(item) || WCFIvarULong(item, "_pinTopTimestamp") > 0 || WCFIvarULong(item, "_starType") > 0;
    if ([tf isEqualToString:@"note"]) return t == 18;
    if ([tf isEqualToString:@"media"]) return t == 2 || t == 4;
    if ([tf isEqualToString:@"loc"]) return t == 6;
    if ([tf isEqualToString:@"file"]) return t == 7;
    if ([tf isEqualToString:@"chat"]) return t == 10 || t == 14;
    if ([tf isEqualToString:@"link"]) {
        if (WCFIvarStr(item, "_link")) return YES;
        if (WCFIvar(item, "_urlItem")) return YES;
        id ll = WCFIvar(item, "_dataList");
        if ([ll isKindOfClass:[NSArray class]]) {
            for (id f in (NSArray *)ll) {
                if (WCFIvarStr(f, "_webPageURL") || WCFIvarStr(f, "_link") || WCFIvar(f, "_urlItem")) return YES;
            }
        }
        return NO;
    }
    if ([tf isEqualToString:@"music"]) {
        if (WCFIvar(item, "_musicShareItem")) return YES;
        id ll = WCFIvar(item, "_dataList");
        if ([ll isKindOfClass:[NSArray class]]) {
            for (id f in (NSArray *)ll) {
                if (WCFIvar(f, "_musicShareItem") || WCFIvarStr(f, "_songAlbumUrl") || WCFIvarStr(f, "_songLyric")) return YES;
            }
        }
        return NO;
    }
    return YES;
}

// 原生风格卡片 cell：标题 / 预览 / 左下来源 / 右下日期 / 右侧缩略图 / 置顶标记
@interface WCFFavCell : UITableViewCell
@property (nonatomic, strong) UIView *card;
@property (nonatomic, strong) UILabel *titleLbl;
@property (nonatomic, strong) UILabel *badgeLbl;
@property (nonatomic, strong) UILabel *previewLbl;
@property (nonatomic, strong) UILabel *sourceLbl;
@property (nonatomic, strong) UILabel *dateLbl;
@property (nonatomic, strong) UIImageView *thumb;
@property (nonatomic, strong) UILabel *playLbl;
@property (nonatomic, assign) BOOL showPlay;
@property (nonatomic, strong) UILabel *checkLbl;
@property (nonatomic, assign) BOOL multiMode;
@property (nonatomic, assign) BOOL checked;
@end
@implementation WCFFavCell
- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)rid {
    self = [super initWithStyle:style reuseIdentifier:rid];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.selectionStyle = UITableViewCellSelectionStyleNone;
        _card = [[UIView alloc] init];
        _card.backgroundColor = [UIColor secondarySystemBackgroundColor];
        _card.layer.cornerRadius = 12;
        _card.layer.masksToBounds = YES;
        [self.contentView addSubview:_card];
        _titleLbl = [UILabel new];
        _titleLbl.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
        _titleLbl.lineBreakMode = NSLineBreakByTruncatingTail;
        [_card addSubview:_titleLbl];
        _badgeLbl = [UILabel new];
        _badgeLbl.font = [UIFont systemFontOfSize:12];
        _badgeLbl.textColor = [UIColor systemYellowColor];
        [_card addSubview:_badgeLbl];
        _previewLbl = [UILabel new];
        _previewLbl.font = [UIFont systemFontOfSize:13];
        _previewLbl.textColor = [UIColor secondaryLabelColor];
        _previewLbl.numberOfLines = 2;
        [_card addSubview:_previewLbl];
        _sourceLbl = [UILabel new];
        _sourceLbl.font = [UIFont systemFontOfSize:12];
        _sourceLbl.textColor = [UIColor secondaryLabelColor];
        _sourceLbl.lineBreakMode = NSLineBreakByTruncatingTail;
        [_card addSubview:_sourceLbl];
        _dateLbl = [UILabel new];
        _dateLbl.font = [UIFont systemFontOfSize:12];
        _dateLbl.textColor = [UIColor secondaryLabelColor];
        _dateLbl.textAlignment = NSTextAlignmentRight;
        [_card addSubview:_dateLbl];
        _thumb = [[UIImageView alloc] init];
        _thumb.contentMode = UIViewContentModeScaleAspectFill;
        _thumb.layer.cornerRadius = 8;
        _thumb.layer.masksToBounds = YES;
        [_card addSubview:_thumb];
        _playLbl = [[UILabel alloc] init];
        _playLbl.text = @"▶";
        _playLbl.font = [UIFont systemFontOfSize:11];
        _playLbl.textColor = [UIColor whiteColor];
        _playLbl.textAlignment = NSTextAlignmentCenter;
        _playLbl.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.45];
        _playLbl.layer.cornerRadius = 11;
        _playLbl.layer.masksToBounds = YES;
        _playLbl.hidden = YES;
        [_card addSubview:_playLbl];
        _checkLbl = [[UILabel alloc] init];
        _checkLbl.text = @"✓";
        _checkLbl.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
        _checkLbl.textColor = [UIColor whiteColor];
        _checkLbl.textAlignment = NSTextAlignmentCenter;
        _checkLbl.layer.cornerRadius = 13;
        _checkLbl.layer.borderWidth = 1.5;
        _checkLbl.layer.borderColor = [UIColor systemGray3Color].CGColor;
        _checkLbl.layer.masksToBounds = YES;
        _checkLbl.hidden = YES;
        [self.contentView addSubview:_checkLbl];
    }
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect cardR = CGRectInset(self.contentView.bounds, 12, 5);
    self.checkLbl.hidden = !self.multiMode;
    if (self.multiMode) {
        self.checkLbl.frame = CGRectMake(14, (self.contentView.bounds.size.height - 26) / 2, 26, 26);
        self.checkLbl.backgroundColor = self.checked ? [UIColor systemGreenColor] : [UIColor clearColor];
        self.checkLbl.layer.borderColor = (self.checked ? [UIColor systemGreenColor] : [UIColor systemGray3Color]).CGColor;
        self.checkLbl.textColor = self.checked ? [UIColor whiteColor] : [UIColor clearColor];
        cardR = CGRectMake(50, 5, self.contentView.bounds.size.width - 50 - 12, self.contentView.bounds.size.height - 10);
    }
    self.card.frame = cardR;
    CGFloat W = cardR.size.width, H = cardR.size.height;
    CGFloat pad = 14;
    BOOL hasThumb = self.thumb.image != nil;
    CGFloat textW = W - pad * 2 - (hasThumb ? 76 : 0);
    self.thumb.frame = hasThumb ? CGRectMake(W - pad - 64, pad + 2, 64, 64) : CGRectZero;
    self.thumb.hidden = !hasThumb;
    self.playLbl.frame = CGRectMake(W - pad - 43, pad + 23, 22, 22);
    self.playLbl.hidden = !(hasThumb && self.showPlay);
    [self.titleLbl sizeToFit];
    CGFloat tw = MIN(self.titleLbl.bounds.size.width, textW - 44);
    self.titleLbl.frame = CGRectMake(pad, pad, tw, 22);
    self.badgeLbl.frame = CGRectMake(pad + tw + 6, pad + 4, 40, 14);
    self.badgeLbl.hidden = self.badgeLbl.text.length == 0;
    CGFloat pvY = pad + 26;
    self.previewLbl.frame = CGRectMake(pad, pvY, textW, H - pvY - 32);
    CGFloat botY = H - 28;
    self.dateLbl.frame = CGRectMake(W - pad - 90, botY, 90, 16);
    self.sourceLbl.frame = CGRectMake(pad, botY, W - pad * 2 - 96, 16);
}
@end

static void WCFSelectFilter(NSString *f);
static void WCFApplyFilterUI(UIViewController *vc);
static void WCFLayoutBar(UIViewController *vc);
static void WCFRefreshTabs(UIViewController *vc);

// 分组覆盖列表：选了某个分组时，盖在原生列表的位置上显示该分组的收藏
@interface WCFOverlayList : NSObject <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) UITableView *table;
@property (nonatomic, strong) NSArray *items;
@property (nonatomic, weak) UIViewController *host;
- (void)reload;
- (void)wcfSearchChanged:(UITextField *)tf;
- (void)wcfSearchBegin:(UITextField *)tf;
- (void)wcfSearchEnd:(UITextField *)tf;
- (void)wcfTypeTabTap:(UIButton *)b;
@end
@implementation WCFOverlayList
- (instancetype)initWithHost:(UIViewController *)host {
    self = [super init];
    if (self) {
        _host = host;
        _table = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
        _table.accessibilityIdentifier = @"WCFOverlayTable";
        _table.backgroundColor = [UIColor systemBackgroundColor];
        _table.dataSource = self;
        _table.delegate = self;
        _table.separatorStyle = UITableViewCellSeparatorStyleNone;
        // 长按菜单走系统上下文菜单（下面 contextMenuConfigurationForRowAtIndexPath），不再自己加手势
        [[NSNotificationCenter defaultCenter] addObserverForName:@"WCFThumbFound" object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
            [_table reloadData];
        }];
        [[NSNotificationCenter defaultCenter] addObserverForName:@"WCFMultiChanged" object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
            [_table reloadData];
        }];
        UILabel *empty = [[UILabel alloc] initWithFrame:CGRectMake(20, 120, 300, 60)];
        empty.text = @"这个分组还没有收藏\n在全部列表里长按任意收藏就能加入";
        empty.numberOfLines = 2;
        empty.textAlignment = NSTextAlignmentCenter;
        empty.textColor = [UIColor secondaryLabelColor];
        empty.font = [UIFont systemFontOfSize:14];
        empty.tag = 991;
        _table.backgroundView = empty;
    }
    return self;
}
- (void)reload {
    NSArray *all = WCFFetchAllFavorites();
    NSArray *filtered = nil;
    if (gFilter == nil) {
        filtered = all;
    } else {
        NSMutableArray *out = [NSMutableArray array];
        for (id item in all) {
            NSString *grp = [[WCFStore shared] groupOfItem:item];
            if (gFilter.length == 0) { if (!grp) [out addObject:item]; }
            else if ([grp isEqualToString:gFilter]) [out addObject:item];
        }
        filtered = out;
    }
    if (gQuery.length) {
        NSMutableArray *out = [NSMutableArray array];
        for (id item in filtered) {
            if ([WCFItemTitle(item) localizedCaseInsensitiveContainsString:gQuery]) [out addObject:item];
        }
        filtered = out;
    }
    if (gTypeFilter) {
        NSMutableArray *out = [NSMutableArray array];
        for (id item in filtered) if (WCFItemMatchesType(item, gTypeFilter)) [out addObject:item];
        filtered = out;
    }
    // 排序按微信原生收藏列表的规则：置顶（按置顶时间倒序）在前，其余按创建时间倒序。
    // 不再跟 m_arrFavItem 的顺序——星标/置顶会调 updateFavoritesItem:，它会改 _updateTime
    // 并让系统重排数组，刚动过的条目会被顶到最上面；_editTime 是创建时间，动操作不会改它。
    self.items = [filtered sortedArrayUsingComparator:^NSComparisonResult(id a, id b) {
        unsigned long long pa = WCFIvarULong(a, "_pinTopTimestamp"), pb = WCFIvarULong(b, "_pinTopTimestamp");
        if ((pa > 0) != (pb > 0)) return (pa > 0) ? NSOrderedAscending : NSOrderedDescending;
        if (pa != pb) return (pa > pb) ? NSOrderedAscending : NSOrderedDescending;
        unsigned long long ta = WCFItemTime(a), tb = WCFItemTime(b);
        if (ta != tb) return (ta > tb) ? NSOrderedAscending : NSOrderedDescending;
        return NSOrderedSame;
    }];
    self.table.backgroundView.hidden = self.items.count > 0;
    [self.table reloadData];
}
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s { return (NSInteger)self.items.count; }
- (CGFloat)tableView:(UITableView *)tv heightForRowAtIndexPath:(NSIndexPath *)ip {
    id item = self.items[ip.row];
    NSString *pv = WCFItemPreview(item, WCFItemTitle(item));
    if (!pv.length) return 74;
    return [[pv componentsSeparatedByString:@"\n"] count] >= 2 ? 108 : 90;
}
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    WCFFavCell *cell = [tv dequeueReusableCellWithIdentifier:@"fav"];
    if (!cell) cell = [[WCFFavCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"fav"];
    id item = self.items[ip.row];
    NSString *title = WCFItemTitle(item);
    cell.titleLbl.text = title;
    cell.previewLbl.text = WCFItemPreview(item, title);
    NSString *src = WCFItemSource(item) ?: WCFItemTypeLabel(item);
    NSString *grp = [[WCFStore shared] groupOfItem:item];
    cell.sourceLbl.text = grp ? [NSString stringWithFormat:@"[%@] %@", grp, src] : src;
    cell.dateLbl.text = WCFRelDate(WCFItemTime(item));
    cell.badgeLbl.text = WCFIvarULong(item, "_pinTopTimestamp") > 0 ? @"📌" : (WCFIvarULong(item, "_starType") > 0 ? @"★" : @"");
    cell.thumb.image = WCFItemThumb(item);
    id tfField = WCFThumbField(item);
    cell.showPlay = tfField && (long long)WCFIvarULong(tfField, "_dataType") == 4;
    cell.multiMode = gMultiSelect;
    NSString *ck = [[WCFStore shared] keyOfItem:item];
    cell.checked = ck && [gSelectedKeys containsObject:ck];
    [cell setNeedsLayout];
    [cell setNeedsLayout];
    return cell;
}
- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    // 系统长按菜单收起那一下，点按可能落到下面的卡片上——菜单动作点完 1.5 秒内不打开任何笔记
    if ([[NSDate date] timeIntervalSince1970] < gSuppressSelectUntil) return;
    id item = self.items[ip.row];
    UIViewController *host = self.host ?: gFavVC;
    if (gMultiSelect) {
        NSString *key = [[WCFStore shared] keyOfItem:item];
        if (key) {
            if (!gSelectedKeys) gSelectedKeys = [NSMutableSet set];
            if ([gSelectedKeys containsObject:key]) [gSelectedKeys removeObject:key];
            else [gSelectedKeys addObject:key];
        }
        [tv reloadRowsAtIndexPaths:@[ip] withRowAnimation:UITableViewRowAnimationNone];
        [[NSNotificationCenter defaultCenter] postNotificationName:@"WCFMultiChanged" object:nil];
        return;
    }
    // 直接打开：不切回原生列表，详情页直接盖上来
    if (!WCFOpenItemNatively(host, item)) {
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"提示" message:@"这条收藏没能定位到原生列表的位置，已阻止打开错误内容。去设置里再导出一次诊断发我，我接着修。" preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [host presentViewController:ac animated:YES completion:nil];
    }
}
// 长按菜单：系统原生上下文菜单（白卡片、圆角、自动锚在卡片上，跟随深/浅色）
// 点菜单预览（卡片本身）默认会打开条目——空实现堵住它，只允许点菜单里的动作
- (void)tableView:(UITableView *)tableView willPerformPreviewActionForMenuWithConfiguration:(UIContextMenuConfiguration *)configuration animator:(id<UIContextMenuInteractionAnimating>)animator {
}
- (UIContextMenuConfiguration *)tableView:(UITableView *)tv contextMenuConfigurationForRowAtIndexPath:(NSIndexPath *)ip point:(CGPoint)point {
    if (gMultiSelect) return nil;
    id item = self.items[ip.row];
    __weak typeof(self) ws = self;
    UIViewController *host = self.host ?: gFavVC;
    BOOL pinned = WCFIvarULong(item, "_pinTopTimestamp") > 0;
    BOOL starred = WCFIvarULong(item, "_starType") > 0 || WCFItemStarred(item);
    UIAction *forward = [UIAction actionWithTitle:@"发送给朋友" image:[UIImage systemImageNamed:@"square.and.arrow.up"] identifier:nil handler:^(__kindof UIAction *a) {
        gSuppressSelectUntil = [[NSDate date] timeIntervalSince1970] + 1.5;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ WCFForwardItemNative(host, item); });
    }];
    UIAction *group = [UIAction actionWithTitle:@"加入分组" image:[UIImage systemImageNamed:@"folder"] identifier:nil handler:^(__kindof UIAction *a) {
        gSuppressSelectUntil = [[NSDate date] timeIntervalSince1970] + 1.5;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ WCFShowAssignSheet(host, item, CGRectZero, nil, ^{ [ws reload]; }); });
    }];
    UIAction *tag = [UIAction actionWithTitle:@"编辑标签" image:[UIImage systemImageNamed:@"tag"] identifier:nil handler:^(__kindof UIAction *a) {
        gSuppressSelectUntil = [[NSDate date] timeIntervalSince1970] + 1.5;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ WCFEditTagNative(host, item); });
    }];
    UIAction *pin = [UIAction actionWithTitle:pinned ? @"取消置顶" : @"置顶" image:[UIImage systemImageNamed:@"pin"] identifier:nil handler:^(__kindof UIAction *a) {
        gSuppressSelectUntil = [[NSDate date] timeIntervalSince1970] + 1.5;
        WCFTogglePinNative(host, item, ^{ [ws reload]; });
    }];
    UIAction *star = [UIAction actionWithTitle:starred ? @"取消星标" : @"星标" image:[UIImage systemImageNamed:@"star"] identifier:nil handler:^(__kindof UIAction *a) {
        gSuppressSelectUntil = [[NSDate date] timeIntervalSince1970] + 1.5;
        WCFToggleStarNative(host, item, ^{ [ws reload]; });
    }];
    UIAction *del = [UIAction actionWithTitle:@"删除" image:[UIImage systemImageNamed:@"trash"] identifier:nil handler:^(__kindof UIAction *a) {
        gSuppressSelectUntil = [[NSDate date] timeIntervalSince1970] + 1.5;
        WCFDeleteItemNative(host, item, ^{ [ws reload]; });
    }];
    del.attributes = UIMenuElementAttributesDestructive;
    UIMenu *menu = [UIMenu menuWithTitle:@"" children:@[forward, group, tag, pin, star, del]];
    return [UIContextMenuConfiguration configurationWithIdentifier:nil previewProvider:nil actionProvider:^UIMenu *(NSArray<UIMenuElement *> *suggested) {
        return menu;
    }];
}

// 左滑按钮（原生同款位置：删除在最外侧，再加加入分组、置顶）
- (UISwipeActionsConfiguration *)tableView:(UITableView *)tv trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)ip {
    if (gMultiSelect) return nil;
    id item = self.items[ip.row];
    __weak typeof(self) ws = self;
    UIViewController *host = self.host ?: gFavVC;
    UIContextualAction *del = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive title:@"删除" handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
        WCFDeleteItemNative(host, item, ^{ [ws reload]; });
        done(YES);
    }];
    UIContextualAction *grp = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal title:@"加入分组" handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
        WCFShowAssignSheet(host, item, CGRectZero, nil, ^{ [ws reload]; });
        done(YES);
    }];
    grp.backgroundColor = [UIColor systemBlueColor];
    BOOL pinned = WCFIvarULong(item, "_pinTopTimestamp") > 0;
    UIContextualAction *pin = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal title:(pinned ? @"取消置顶" : @"置顶") handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
        WCFTogglePinNative(host, item, ^{ [ws reload]; });
        done(YES);
    }];
    pin.backgroundColor = [UIColor systemGrayColor];
    return [UISwipeActionsConfiguration configurationWithActions:@[del, grp, pin]];
}
- (void)wcfSearchChanged:(UITextField *)tf {
    gQuery = tf.text.length ? tf.text : nil;
    [self reload];
}
- (void)wcfSearchBegin:(UITextField *)tf { tf.textAlignment = NSTextAlignmentLeft; }
- (void)wcfSearchEnd:(UITextField *)tf {
    if (!tf.text.length) tf.textAlignment = NSTextAlignmentCenter;
    [tf resignFirstResponder];
}
- (void)wcfTypeTabTap:(UIButton *)b {
    gTypeFilter = b.accessibilityIdentifier.length ? b.accessibilityIdentifier : nil;
    WCFRefreshTabs(self.host ?: gFavVC);
    [self reload];
}
@end

// 分组栏：横排 chips，钉在原生列表上方
// 深/浅色自适应底色：之前写死深色，切到白天模式后搜索框和分组栏还是黑的
static UIColor *WCFSearchBGColor(void) {
    return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *tc) {
        return tc.userInterfaceStyle == UIUserInterfaceStyleDark
            ? [UIColor colorWithWhite:0.13 alpha:1.0]
            : [UIColor colorWithWhite:0.94 alpha:1.0];
    }];
}
static UIColor *WCFBarBGColor(void) {
    return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *tc) {
        return tc.userInterfaceStyle == UIUserInterfaceStyleDark
            ? [UIColor colorWithWhite:0.10 alpha:0.97]
            : [UIColor colorWithWhite:1.0 alpha:0.97];
    }];
}

@interface WCFChipBar : UIView
@property (nonatomic, strong) UIScrollView *scroll;
- (void)refresh;
@end
@implementation WCFChipBar
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        // 悬浮底栏样式（胶囊）：底色随深/浅色模式自动切换，边框和阴影在切换时重刷
        self.backgroundColor = WCFBarBGColor();
        self.layer.cornerRadius = kBarH / 2;
        self.layer.borderWidth = 0.5;
        self.layer.shadowColor = [UIColor blackColor].CGColor;
        self.layer.shadowOffset = CGSizeMake(0, 4);
        self.layer.shadowRadius = 12;
        [self wcfApplyChrome];
        _scroll = [[UIScrollView alloc] initWithFrame:self.bounds];
        _scroll.accessibilityIdentifier = @"WCFChipScroll";
        [[NSNotificationCenter defaultCenter] addObserverForName:@"WCFMultiChanged" object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
            [self refresh];
        }];
        _scroll.showsHorizontalScrollIndicator = NO;
        _scroll.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [self addSubview:_scroll];
    }
    return self;
}
- (void)wcfApplyChrome {
    BOOL dark = self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark;
    self.layer.borderColor = (dark ? [UIColor colorWithWhite:1 alpha:0.15] : [UIColor colorWithWhite:0 alpha:0.10]).CGColor;
    self.layer.shadowOpacity = dark ? 0.35f : 0.18f;
}
- (void)traitCollectionDidChange:(UITraitCollection *)prev {
    [super traitCollectionDidChange:prev];
    if ([self.traitCollection hasDifferentColorAppearanceComparedToTraitCollection:prev]) {
        [self wcfApplyChrome];
        [self refresh];
    }
}
- (NSArray<NSString *> *)chipKeys {
    NSMutableArray *a = [NSMutableArray arrayWithObjects:@"全部", @"未分组", nil];
    [a addObjectsFromArray:[WCFStore shared].groups];
    [a addObject:@"＋ 新建"];
    [a addObject:@"⚙ 管理"];
    [a addObject:@"☑ 多选"];
    return a;
}
- (NSInteger)countForKey:(NSString *)key {
    NSArray *all = WCFFetchAllFavorites();
    if ([key isEqualToString:@"全部"]) return (NSInteger)all.count;
    NSInteger n = 0;
    for (id item in all) {
        NSString *grp = [[WCFStore shared] groupOfItem:item];
        if ([key isEqualToString:@"未分组"]) { if (!grp) n++; }
        else if ([grp isEqualToString:key]) n++;
    }
    return n;
}
- (void)refresh {
    for (UIView *v in [self.scroll.subviews copy]) [v removeFromSuperview];
    if (gMultiSelect) {
        CGFloat mx = 10;
        NSString *cnt = [NSString stringWithFormat:@"已选 %lu 条", (unsigned long)gSelectedKeys.count];
        UILabel *cl = [[UILabel alloc] initWithFrame:CGRectMake(mx, 9, 86, 28)];
        cl.text = cnt; cl.font = [UIFont systemFontOfSize:13]; cl.textColor = [UIColor secondaryLabelColor];
        cl.textAlignment = NSTextAlignmentCenter;
        [self.scroll addSubview:cl];
        mx += 90;
        NSArray *defs = @[@[@"ms:group", @"加入分组"], @[@"ms:save", @"存相册"], @[@"ms:delete", @"删除"], @[@"ms:done", @"完成"]];
        for (NSArray *d in defs) {
            UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
            [b setTitle:d[1] forState:UIControlStateNormal];
            b.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
            [b setTitleColor:([d[0] isEqualToString:@"ms:delete"] ? [UIColor systemRedColor] : [UIColor labelColor]) forState:UIControlStateNormal];
            b.backgroundColor = [UIColor secondarySystemBackgroundColor];
            b.layer.cornerRadius = 14;
            CGSize sz = [d[1] sizeWithAttributes:@{NSFontAttributeName: b.titleLabel.font}];
            b.frame = CGRectMake(mx, 9, sz.width + 26, 28);
            b.accessibilityIdentifier = d[0];
            [b addTarget:self action:@selector(onChip:) forControlEvents:UIControlEventTouchUpInside];
            [self.scroll addSubview:b];
            mx += b.frame.size.width + 8;
        }
        self.scroll.contentSize = CGSizeMake(mx + 2, kBarH);
        return;
    }
    // 选中的分组若已被删，回到全部
    if (gFilter.length && ![[WCFStore shared].groups containsObject:gFilter]) gFilter = nil;
    CGFloat x = 10;
    for (NSString *t in [self chipKeys]) {
        BOOL isAction = [t hasPrefix:@"＋"] || [t hasPrefix:@"⚙"] || [t hasPrefix:@"☑"];
        BOOL selected = !isAction && ((gFilter == nil && [t isEqualToString:@"全部"]) ||
                                      (gFilter != nil && [t isEqualToString:(gFilter.length ? gFilter : @"未分组")]));
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        NSString *disp = t;
        if (!isAction && WCFShowCount()) disp = [NSString stringWithFormat:@"%@ %ld", t, (long)[self countForKey:t]];
        [b setTitle:disp forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:14];
        [b setTitleColor:(selected ? [UIColor whiteColor] : [UIColor labelColor]) forState:UIControlStateNormal];
        b.backgroundColor = selected ? [UIColor systemGreenColor] : [UIColor secondarySystemBackgroundColor];
        b.layer.cornerRadius = 14;
        CGSize sz = [disp sizeWithAttributes:@{NSFontAttributeName: b.titleLabel.font}];
        b.frame = CGRectMake(x, 9, sz.width + 26, 28);
        b.accessibilityIdentifier = t;
        [b addTarget:self action:@selector(onChip:) forControlEvents:UIControlEventTouchUpInside];
        UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(onChipLongPress:)];
        lp.minimumPressDuration = 0.6;
        [b addGestureRecognizer:lp];
        [self.scroll addSubview:b];
        x += b.frame.size.width + 8;
    }
    self.scroll.contentSize = CGSizeMake(x + 2, kBarH);
}
- (void)onChip:(UIButton *)sender {
    NSString *t = sender.accessibilityIdentifier;
    UIViewController *host = gFavVC;
    if ([t hasPrefix:@"☑"]) {
        gMultiSelect = YES;
        if (!gSelectedKeys) gSelectedKeys = [NSMutableSet set]; else [gSelectedKeys removeAllObjects];
        [[NSNotificationCenter defaultCenter] postNotificationName:@"WCFMultiChanged" object:nil];
        [self refresh];
        return;
    }
    if ([t hasPrefix:@"ms:"]) {
        NSMutableArray *sel = [NSMutableArray array];
        for (id it in WCFFetchAllFavorites()) {
            NSString *k = [[WCFStore shared] keyOfItem:it];
            if (k && [gSelectedKeys containsObject:k]) [sel addObject:it];
        }
        if ([t isEqualToString:@"ms:done"]) {
            gMultiSelect = NO;
            [gSelectedKeys removeAllObjects];
            [[NSNotificationCenter defaultCenter] postNotificationName:@"WCFMultiChanged" object:nil];
            [self refresh];
            return;
        }
        if (!sel.count) { WCFToast(host, @"还没选", @"先点几条收藏再操作。"); return; }
        if ([t isEqualToString:@"ms:group"]) {
            __weak typeof(self) ws = self;
            WCFShowAssignSheetMulti(host, sel, ^{
                gMultiSelect = NO;
                [gSelectedKeys removeAllObjects];
                [[NSNotificationCenter defaultCenter] postNotificationName:@"WCFMultiChanged" object:nil];
                [ws refresh];
            });
            return;
        }
        if ([t isEqualToString:@"ms:delete"]) {
            UIAlertController *ac = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:@"删除 %lu 条收藏？", (unsigned long)sel.count] message:@"将调用微信原生删除，删后无法恢复。" preferredStyle:UIAlertControllerStyleAlert];
            [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
            [ac addAction:[UIAlertAction actionWithTitle:@"删除" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
                WCFPerformDeleteItems(host, sel);
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.9 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    NSMutableSet *remain = [NSMutableSet set];
                    for (id it in WCFFetchAllFavorites()) {
                        NSString *k = [[WCFStore shared] keyOfItem:it];
                        if (k) [remain addObject:k];
                    }
                    NSInteger gone = 0;
                    WCFStore *st = [WCFStore shared];
                    for (id it in sel) {
                        NSString *k = [st keyOfItem:it];
                        if (k && ![remain containsObject:k]) { gone++; [st.map removeObjectForKey:k]; }
                    }
                    if (gone) [st save];
                    gMultiSelect = NO;
                    [gSelectedKeys removeAllObjects];
                    [[NSNotificationCenter defaultCenter] postNotificationName:@"WCFMultiChanged" object:nil];
                    [self refresh];
                    WCFToast(host, @"批量删除完成", [NSString stringWithFormat:@"已删除 %ld 条%@。", (long)gone, gone == (NSInteger)sel.count ? @"" : @"，其余没删掉（方法没对上，导出诊断发我）"]);
                });
            }]];
            WCFPresentSheet(host, ac);
            return;
        }
        if ([t isEqualToString:@"ms:save"]) {
            SEL bs = NSSelectorFromString(@"startBatchSaveWithSelectedItems:reportParams:");
            if ([host respondsToSelector:bs]) {
                @try {
                    ((void (*)(id, SEL, id, id))objc_msgSend)(host, bs, sel, nil);
                    WCFToast(host, @"已调用批量保存", @"图片/视频由微信存到相册，去相册确认一下。");
                } @catch (__unused id e) {
                    WCFToast(host, @"存相册没接上", @"原生批量保存调用失败，导出诊断发我修。");
                }
            } else {
                WCFToast(host, @"存相册没接上", @"没找到原生批量保存入口，导出诊断发我修。");
            }
            return;
        }
        return;
    }
    if ([t hasPrefix:@"⚙"]) {
        [host.navigationController pushViewController:[WCFSettingsViewController new] animated:YES];
        return;
    }
    if ([t hasPrefix:@"＋"]) {
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"新建分组" message:nil preferredStyle:UIAlertControllerStyleAlert];
        [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) { tf.placeholder = @"分组名"; }];
        [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        [ac addAction:[UIAlertAction actionWithTitle:@"创建" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            NSString *name = [ac.textFields.firstObject.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            if (!name.length) return;
            WCFStore *st = [WCFStore shared];
            if (![st.groups containsObject:name]) { [st.groups addObject:name]; [st save]; }
            WCFSelectFilter(name);
        }]];
        [host presentViewController:ac animated:YES completion:nil];
        return;
    }
    if ([t isEqualToString:@"全部"]) WCFSelectFilter(nil);
    else if ([t isEqualToString:@"未分组"]) WCFSelectFilter(@"");
    else WCFSelectFilter(t);
}
- (void)onChipLongPress:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    NSString *t = [(UIButton *)g.view accessibilityIdentifier];
    if (!t || [t isEqualToString:@"全部"] || [t isEqualToString:@"未分组"] || [t hasPrefix:@"＋"] || [t hasPrefix:@"⚙"]) return;
    UIViewController *host = gFavVC;
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:t message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:@"重命名" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"重命名分组" message:nil preferredStyle:UIAlertControllerStyleAlert];
        [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) { tf.text = t; }];
        [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        [ac addAction:[UIAlertAction actionWithTitle:@"保存" style:UIAlertActionStyleDefault handler:^(UIAlertAction *b) {
            NSString *name = [ac.textFields.firstObject.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            if (!name.length || [name isEqualToString:t]) return;
            WCFStore *st = [WCFStore shared];
            NSInteger idx = [st.groups indexOfObject:t];
            if (idx != NSNotFound) [st.groups replaceObjectAtIndex:idx withObject:name];
            for (NSString *k in [st.map allKeys]) if ([st.map[k] isEqualToString:t]) st.map[k] = name;
            [st save];
            if ([gFilter isEqualToString:t]) gFilter = name;
            WCFApplyFilterUI(host);
        }]];
        [host presentViewController:ac animated:YES completion:nil];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"删除分组" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        WCFStore *st = [WCFStore shared];
        [st.groups removeObject:t];
        for (NSString *k in [st.map allKeys]) if ([st.map[k] isEqualToString:t]) [st.map removeObjectForKey:k];
        [st save];
        if ([gFilter isEqualToString:t]) gFilter = nil;
        WCFApplyFilterUI(host);
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    if (sheet.popoverPresentationController) {
        sheet.popoverPresentationController.sourceView = g.view;
        sheet.popoverPresentationController.sourceRect = g.view.bounds;
    }
    [host presentViewController:sheet animated:YES completion:nil];
}
@end

static WCFChipBar *WCFGetBar(UIViewController *vc) {
    return objc_getAssociatedObject(vc, kBarKey);
}
static WCFOverlayList *WCFGetOverlay(UIViewController *vc, BOOL create) {
    WCFOverlayList *ov = objc_getAssociatedObject(vc, kOverlayKey);
    if (!ov && create) {
        ov = [[WCFOverlayList alloc] initWithHost:vc];
        objc_setAssociatedObject(vc, kOverlayKey, ov, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return ov;
}

// 顶部搜索框（仿原生：常驻在列表上方，输入即筛选）
static UITextField *WCFGetSearchField(UIViewController *vc, BOOL create) {
    UITextField *f = objc_getAssociatedObject(vc, kSearchKey);
    if (!f && create) {
        f = [[UITextField alloc] init];
        f.backgroundColor = WCFSearchBGColor();
        f.layer.cornerRadius = 10;
        f.font = [UIFont systemFontOfSize:15];
        f.textColor = [UIColor labelColor];
        f.attributedPlaceholder = [[NSAttributedString alloc] initWithString:@"🔍 搜索" attributes:@{NSForegroundColorAttributeName: [UIColor secondaryLabelColor]}];
        UIView *pad = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 12, 1)];
        f.leftView = pad;
        f.leftViewMode = UITextFieldViewModeAlways;
        f.clearButtonMode = UITextFieldViewModeWhileEditing;
        f.returnKeyType = UIReturnKeyDone;
        f.textAlignment = NSTextAlignmentCenter; // 空时居中（原生同款），开始输入切左对齐
        f.accessibilityIdentifier = @"WCFSearchField";
        [f addTarget:WCFGetOverlay(vc, YES) action:@selector(wcfSearchChanged:) forControlEvents:UIControlEventEditingChanged];
        [f addTarget:WCFGetOverlay(vc, YES) action:@selector(wcfSearchBegin:) forControlEvents:UIControlEventEditingDidBegin];
        [f addTarget:WCFGetOverlay(vc, YES) action:@selector(wcfSearchEnd:) forControlEvents:UIControlEventEditingDidEnd];
        gQuery = nil; // 新页面从空搜索开始
        objc_setAssociatedObject(vc, kSearchKey, f, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return f;
}

// 顶部类型标签（仿原生：全部/星标/笔记/图片与视频/位置/文件/聊天记录）
static UIScrollView *WCFGetTabs(UIViewController *vc, BOOL create) {
    UIScrollView *sv = objc_getAssociatedObject(vc, kTabsKey);
    if (!sv && create) {
        sv = [[UIScrollView alloc] init];
        sv.showsHorizontalScrollIndicator = NO;
        sv.scrollEnabled = NO; // 标签排满一行、不可拖（位置由 WCFLayoutTabs 按字数比例分配）
        sv.accessibilityIdentifier = @"WCFTabs";
        NSArray *defs = @[@[@"全部", @""], @[@"星标", @"star"], @[@"笔记", @"note"], @[@"图片与视频", @"media"], @[@"位置", @"loc"], @[@"文件", @"file"], @[@"聊天记录", @"chat"], @[@"链接", @"link"], @[@"音乐", @"music"]];
        CGFloat x = 16;
        for (NSArray *d in defs) {
            UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
            [b setTitle:d[0] forState:UIControlStateNormal];
            b.titleLabel.font = [UIFont systemFontOfSize:14];
            b.accessibilityIdentifier = d[1];
            [b addTarget:WCFGetOverlay(vc, YES) action:@selector(wcfTypeTabTap:) forControlEvents:UIControlEventTouchUpInside];
            [b sizeToFit];
            b.frame = CGRectMake(x, 0, b.bounds.size.width + 6, 34);
            x += b.bounds.size.width + 26;
            [sv addSubview:b];
        }
        sv.contentSize = CGSizeMake(x, 34);
        gTypeFilter = nil; // 新页面从全部类型开始
        objc_setAssociatedObject(vc, kTabsKey, sv, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return sv;
}

static void WCFRefreshTabs(UIViewController *vc) {
    UIScrollView *sv = WCFGetTabs(vc, NO);
    if (!sv) return;
    for (UIView *v in sv.subviews) {
        if (![v isKindOfClass:[UIButton class]]) continue;
        UIButton *b = (UIButton *)v;
        BOOL sel = (gTypeFilter == nil && b.accessibilityIdentifier.length == 0) || [b.accessibilityIdentifier isEqualToString:(gTypeFilter ?: @"")];
        [b setTitleColor:sel ? [UIColor labelColor] : [UIColor secondaryLabelColor] forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:14 weight:sel ? UIFontWeightSemibold : UIFontWeightRegular];
    }
}

// 标签按标题字数比例分配宽度、排满一行（不可拖动）
static void WCFLayoutTabs(UIViewController *vc) {
    UIScrollView *sv = WCFGetTabs(vc, NO);
    if (!sv || sv.bounds.size.width < 50) return;
    NSMutableArray *btns = [NSMutableArray array];
    CGFloat total = 0;
    for (UIView *v in sv.subviews) {
        if (![v isKindOfClass:[UIButton class]]) continue;
        [btns addObject:v];
        total += MAX((CGFloat)[[(UIButton *)v titleForState:UIControlStateNormal] length], 2.0);
    }
    if (!btns.count || total <= 0) return;
    CGFloat W = sv.bounds.size.width;
    CGFloat x = 0;
    for (UIButton *b in btns) {
        CGFloat len = MAX((CGFloat)[[b titleForState:UIControlStateNormal] length], 2.0);
        CGFloat bw = floor(W * len / total);
        b.frame = CGRectMake(x, 0, bw, 32);
        b.titleLabel.adjustsFontSizeToFitWidth = YES;
        b.titleLabel.minimumScaleFactor = 0.75;
        x += bw;
    }
    UIButton *last = btns.lastObject;
    last.frame = CGRectMake(last.frame.origin.x, 0, W - last.frame.origin.x, 32);
    sv.contentSize = CGSizeMake(W, 32);
}

// 把搜索框和类型标签摆到第一张卡片上方（原生同款位置），并压到列表上层
static void WCFLayoutTopViews(UIViewController *vc) {
    @try {
        UIView *list = WCFNativeListView(vc.view);
        if (!list || !list.superview) return;
        UIView *host = list.superview;
        CGFloat w = host.bounds.size.width;
        CGFloat cardTop = gCardY;
        UITextField *sf = WCFGetSearchField(vc, NO);
        if (sf) {
            if (sf.superview != host) [host addSubview:sf];
            sf.frame = CGRectMake(12, cardTop - 84, w - 24, 42);
            [host bringSubviewToFront:sf];
        }
        UIScrollView *tabs = WCFGetTabs(vc, NO);
        if (tabs) {
            if (tabs.superview != host) [host addSubview:tabs];
            tabs.frame = CGRectMake(0, cardTop - 38, w, 32);
            WCFLayoutTabs(vc);
            [host bringSubviewToFront:tabs];
        }
    } @catch (__unused id e) {}
}

static void WCFApplyFilterUI(UIViewController *vc) {
    @try {
        if (!vc) return;
        WCFChipBar *bar = WCFGetBar(vc);
        [bar refresh];
        if (!WCFEnabled() || !WCFShowButton()) return;
        UIView *list = WCFNativeListView(vc.view);
        if (!list || !list.superview) return;
        // 直接覆盖原生页面：我们的列表贴在原生列表正上方（页面自带的搜索框等在更上层，不会被盖住），
        // 原生列表藏起来（数据还留着，用来定位打开）
        WCFOverlayList *ov = WCFGetOverlay(vc, YES);
        ov.host = vc;
        ov.table.frame = list.frame;
        if (ov.table.superview != list.superview) [list.superview insertSubview:ov.table aboveSubview:list];
        // 第一卡位置直接向原生表校准：读原生表第一行的真实矩形，我们的表和它对齐，不再靠估算
        // 我们的表关掉安全区自动叠加：inset 设多少，第一卡就落在哪，不再被系统二次加工
        CGFloat cardY = 184;
        @try {
            if ([list isKindOfClass:[UITableView class]]) {
                UITableView *nt = (UITableView *)list;
                if ([nt numberOfSections] > 0 && [nt numberOfRowsInSection:0] > 0) {
                    CGRect rr = [nt rectForRowAtIndexPath:[NSIndexPath indexPathForRow:0 inSection:0]];
                    CGRect cv = [nt convertRect:rr toView:list.superview];
                    if (cv.origin.y > 60 && cv.origin.y < 400) cardY = cv.origin.y;
                }
            }
        } @catch (__unused id e) {}
        if (cardY == 184) { @try { cardY = [vc.view convertPoint:CGPointMake(0, 184) toView:list.superview].y; } @catch (__unused id e) {} }
        gCardY = cardY;
        CGFloat topInset = cardY - list.frame.origin.y;
        if (topInset < 100) topInset = 100;
        if (topInset > 340) topInset = 340;
        ov.table.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
        UIEdgeInsets in = UIEdgeInsetsMake(topInset, 0, kBarH + 40, 0);
        ov.table.contentInset = in;
        ov.table.scrollIndicatorInsets = in;
        // 改完 inset 后系统不会自动回正滚动位置，停在顶部时会整体上移一截——手动钉回
        if (ov.table.contentOffset.y < 0 && ov.table.contentOffset.y != -in.top) ov.table.contentOffset = CGPointMake(0, -in.top);
        // 顶部搜索框 + 类型标签（原生同款位置）
        WCFGetSearchField(vc, YES);
        WCFGetTabs(vc, YES);
        WCFRefreshTabs(vc);
        WCFLayoutTopViews(vc);
        if (bar) [list.superview bringSubviewToFront:bar];
        list.hidden = YES;
        [ov reload];
    } @catch (__unused id e) {}
}

static void WCFSelectFilter(NSString *f) {
    gFilter = f;
    WCFApplyFilterUI(gFavVC);
}

// 布局：分组栏是悬浮在屏幕底部的胶囊（不挪原生列表的位置，避免顶到状态栏/搜索框）；每次布局校正一次
static void WCFLayoutBar(UIViewController *vc) {
    @try {
        WCFChipBar *bar = WCFGetBar(vc);
        if (!bar) return;
        UIView *list = WCFNativeListView(vc.view);
        if (!list || !list.superview) return;
        UIView *host = list.superview;
        if (bar.superview != host) [host addSubview:bar];
        CGFloat w = host.bounds.size.width;
        CGFloat bottomInset = vc.view.safeAreaInsets.bottom;
        bar.frame = CGRectMake(10, host.bounds.size.height - bottomInset - kBarH - 8, w - 20, kBarH);
        [host bringSubviewToFront:bar];
        WCFOverlayList *ov = WCFGetOverlay(vc, NO);
        if (ov.table.superview) {
            ov.table.frame = list.frame;
            list.hidden = YES;
            [host bringSubviewToFront:ov.table];
            WCFLayoutTopViews(vc);
            [host bringSubviewToFront:bar];
        }
    } @catch (__unused id e) {}
}

static void WCFInstallBar(UIViewController *vc) {
    @try {
        if (!WCFEnabled() || !WCFShowButton()) {
            // 关闭时：还原原生列表布局，撤掉分组栏和覆盖层
            WCFChipBar *bar = WCFGetBar(vc);
            if (bar) {
                UIView *list = WCFNativeListView(vc.view);
                NSValue *stored = objc_getAssociatedObject(vc, kOrigFrameKey);
                if (list && stored) list.frame = [stored CGRectValue];
                if (list) list.hidden = NO; // 还原原生列表显示
                [bar removeFromSuperview];
                objc_setAssociatedObject(vc, kBarKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                objc_setAssociatedObject(vc, kOrigFrameKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                [WCFGetOverlay(vc, NO).table removeFromSuperview];
                [WCFGetSearchField(vc, NO) removeFromSuperview];
                [WCFGetTabs(vc, NO) removeFromSuperview];
                objc_setAssociatedObject(vc, kSearchKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                objc_setAssociatedObject(vc, kTabsKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            return;
        }
        if (WCFGetBar(vc)) { WCFLayoutBar(vc); return; }
        UIView *list = WCFNativeListView(vc.view);
        if (!list || !list.superview) return;
        WCFChipBar *bar = [[WCFChipBar alloc] initWithFrame:CGRectMake(0, 0, list.frame.size.width, kBarH)];
        objc_setAssociatedObject(vc, kBarKey, bar, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [list.superview addSubview:bar];
        [bar refresh];
        WCFLayoutBar(vc);
        WCFApplyFilterUI(vc);
    } @catch (__unused id e) {}
}

#pragma mark - 分组管理页

@interface WCFGroupsViewController : UIViewController <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) UIScrollView *chipBar;
@property (nonatomic, strong) UITableView *table;
@property (nonatomic, strong) NSArray *allItems;
@property (nonatomic, strong) NSArray *shownItems;
@property (nonatomic, copy) NSString *filter;
@end

@implementation WCFGroupsViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"收藏分组";
    self.view.backgroundColor = [UIColor systemBackgroundColor];
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"设置" style:UIBarButtonItemStylePlain
                                        target:self action:@selector(openSettings)];
    self.allItems = WCFFetchAllFavorites();
    [self buildUI];
    [self applyFilter];
}
- (void)openSettings {
    [self.navigationController pushViewController:[WCFSettingsViewController new] animated:YES];
}
- (void)buildUI {
    self.chipBar = [[UIScrollView alloc] initWithFrame:CGRectMake(0, 0, self.view.bounds.size.width, 48)];
    self.chipBar.showsHorizontalScrollIndicator = NO;
    self.chipBar.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [self.view addSubview:self.chipBar];
    self.table = [[UITableView alloc] initWithFrame:CGRectMake(0, 48, self.view.bounds.size.width, self.view.bounds.size.height - 48) style:UITableViewStylePlain];
    self.table.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.table.dataSource = self;
    self.table.delegate = self;
    self.table.rowHeight = 64;
    [self.view addSubview:self.table];
    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(onLongPress:)];
    lp.minimumPressDuration = 0.45;
    [self.table addGestureRecognizer:lp];
    [self rebuildChips];
}
- (NSArray<NSString *> *)chipTitles {
    NSMutableArray *a = [NSMutableArray arrayWithObjects:@"全部", @"未分组", nil];
    [a addObjectsFromArray:[WCFStore shared].groups];
    [a addObject:@"＋ 新建分组"];
    return a;
}
- (NSInteger)countForChip:(NSString *)key {
    if ([key isEqualToString:@"全部"]) return (NSInteger)self.allItems.count;
    NSInteger n = 0;
    for (id item in self.allItems) {
        NSString *grp = [[WCFStore shared] groupOfItem:item];
        if ([key isEqualToString:@"未分组"]) { if (!grp) n++; }
        else if ([grp isEqualToString:key]) n++;
    }
    return n;
}
- (void)rebuildChips {
    for (UIView *v in [self.chipBar.subviews copy]) [v removeFromSuperview];
    CGFloat x = 10;
    for (NSString *t in [self chipTitles]) {
        BOOL isNew = [t hasPrefix:@"＋"];
        BOOL selected = !isNew && ((self.filter == nil && [t isEqualToString:@"全部"]) ||
                                   (self.filter != nil && [t isEqualToString:(self.filter.length ? self.filter : @"未分组")]));
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        NSString *disp = t;
        if (!isNew && WCFShowCount()) disp = [NSString stringWithFormat:@"%@ %ld", t, (long)[self countForChip:t]];
        [b setTitle:disp forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:14];
        [b setTitleColor:(selected ? [UIColor whiteColor] : [UIColor labelColor]) forState:UIControlStateNormal];
        b.backgroundColor = selected ? [UIColor systemGreenColor] : [UIColor secondarySystemBackgroundColor];
        b.layer.cornerRadius = 14;
        CGSize sz = [disp sizeWithAttributes:@{NSFontAttributeName: b.titleLabel.font}];
        b.frame = CGRectMake(x, 10, sz.width + 26, 28);
        b.accessibilityIdentifier = t;
        [b addTarget:self action:@selector(onChip:) forControlEvents:UIControlEventTouchUpInside];
        [self.chipBar addSubview:b];
        x += b.frame.size.width + 8;
    }
    self.chipBar.contentSize = CGSizeMake(x + 2, 48);
}
- (void)onChip:(UIButton *)sender {
    NSString *t = sender.accessibilityIdentifier;
    if ([t hasPrefix:@"＋"]) {
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"新建分组" message:nil preferredStyle:UIAlertControllerStyleAlert];
        [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) { tf.placeholder = @"分组名"; }];
        [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        [ac addAction:[UIAlertAction actionWithTitle:@"创建" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            NSString *name = [ac.textFields.firstObject.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            if (!name.length) return;
            WCFStore *st = [WCFStore shared];
            if (![st.groups containsObject:name]) { [st.groups addObject:name]; [st save]; }
            self.filter = name;
            [self rebuildChips];
            [self applyFilter];
        }]];
        [self presentViewController:ac animated:YES completion:nil];
        return;
    }
    if ([t isEqualToString:@"全部"]) self.filter = nil;
    else if ([t isEqualToString:@"未分组"]) self.filter = @"";
    else self.filter = t;
    [self rebuildChips];
    [self applyFilter];
}
- (void)applyFilter {
    if (self.filter == nil) {
        self.shownItems = self.allItems;
    } else {
        NSMutableArray *out = [NSMutableArray array];
        for (id item in self.allItems) {
            NSString *grp = [[WCFStore shared] groupOfItem:item];
            if (self.filter.length == 0) { if (!grp) [out addObject:item]; }
            else if ([grp isEqualToString:self.filter]) [out addObject:item];
        }
        self.shownItems = out;
    }
    [self.table reloadData];
}
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s { return (NSInteger)self.shownItems.count; }
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *cell = [tv dequeueReusableCellWithIdentifier:@"c"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"c"];
    id item = self.shownItems[ip.row];
    cell.textLabel.text = WCFItemTitle(item);
    cell.textLabel.font = [UIFont systemFontOfSize:15];
    unsigned long long et = WCFItemTime(item);
    NSString *dateStr = @"";
    if (et) {
        NSDateFormatter *f = [NSDateFormatter new];
        f.dateFormat = @"yyyy-MM-dd";
        dateStr = [f stringFromDate:[NSDate dateWithTimeIntervalSince1970:et]];
    }
    NSString *grp = [[WCFStore shared] groupOfItem:item];
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%@  %@%@", WCFTypeName(WCFItemType(item)), dateStr, grp ? [NSString stringWithFormat:@"  ·  [%@]", grp] : @""];
    cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
    return cell;
}
- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    id item = self.shownItems[ip.row];
    if (!WCFOpenItemNatively(gFavVC, item)) {
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"提示" message:@"没能定位到这条收藏在原生列表里的位置，请回收藏页手动打开（分组信息已保存）。" preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:ac animated:YES completion:nil];
    }
}
- (void)onLongPress:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    CGPoint p = [g locationInView:self.table];
    NSIndexPath *ip = [self.table indexPathForRowAtPoint:p];
    if (!ip) return;
    id item = self.shownItems[ip.row];
    __weak typeof(self) ws = self;
    WCFShowAssignSheet(self, item, [self.table rectForRowAtIndexPath:ip], self.table, ^{ [ws applyFilter]; });
}
@end

#pragma mark - 诊断导出（采集当前微信版本的真实结构，复制后粘贴给我看）

static NSString *WCFDumpObject(id obj) {
    NSMutableString *out = [NSMutableString string];
    if (!obj) return @"(nil)\n";
    Class cls = [obj class];
    for (int depth = 0; cls && depth < 6; depth++, cls = class_getSuperclass(cls)) {
        unsigned int cnt = 0;
        Ivar *ivs = class_copyIvarList(cls, &cnt);
        for (unsigned int i = 0; i < cnt; i++) {
            const char *nm = ivar_getName(ivs[i]);
            const char *te = ivar_getTypeEncoding(ivs[i]);
            if (!nm || !te) continue;
            @try {
                if (te[0] == '@') {
                    id v = WCFIvar(obj, nm);
                    if (!v) [out appendFormat:@"  %s : @ = nil\n", nm];
                    else if ([v isKindOfClass:[NSString class]]) {
                        NSString *s = (NSString *)v;
                        if (s.length > 60) s = [[s substringToIndex:60] stringByAppendingString:@"…"];
                        [out appendFormat:@"  %s : @ = STR \"%@\"\n", nm, s];
                    } else if ([v isKindOfClass:[NSNumber class]]) {
                        [out appendFormat:@"  %s : @ = NUM %@\n", nm, v];
                    } else if ([v isKindOfClass:[NSArray class]]) {
                        id f = [(NSArray *)v firstObject];
                        [out appendFormat:@"  %s : @ = ARR[%lu] of %@\n", nm, (unsigned long)[(NSArray *)v count], f ? NSStringFromClass([f class]) : @"-"];
                    } else {
                        [out appendFormat:@"  %s : @ = %@\n", nm, NSStringFromClass([v class])];
                    }
                } else if (strchr("qQlLiIcsSBdf", te[0])) {
                    [out appendFormat:@"  %s : %s = %llu\n", nm, te, WCFIvarULong(obj, nm)];
                } else {
                    [out appendFormat:@"  %s : %s\n", nm, te];
                }
            } @catch (__unused id e) {}
        }
        if (ivs) free(ivs);
        if (cls == [NSObject class]) break;
    }
    return out;
}

static NSString *WCFBuildDiagnostic(void) {
    NSMutableString *r = [NSMutableString string];
    [r appendString:@"== WCFavGroups 诊断 v3.7.11 ==\n"];
    NSString *ver = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    [r appendFormat:@"微信版本: %@\n", ver ?: @"?"];
    @try {
        NSString *p = [WCFStore path];
        BOOL exists = [[NSFileManager defaultManager] fileExistsAtPath:p];
        NSDictionary *fd = [NSDictionary dictionaryWithContentsOfFile:p];
        NSDictionary *md = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"WCFStoreMirror"];
        [r appendFormat:@"存储路径: %@\n上次写盘成功: %@ 文件存在: %@ 文件内分组: %lu 镜像分组: %lu 当前分组: %lu\n",
            p, gStoreWriteOK ? @"是" : @"否", exists ? @"是" : @"否",
            (unsigned long)[(NSArray *)(fd[@"groups"] ?: @[]) count],
            (unsigned long)[(NSArray *)(md[@"groups"] ?: @[]) count],
            (unsigned long)[WCFStore shared].groups.count];
    } @catch (__unused id e) {}
    NSArray *items = WCFFetchAllFavorites();
    [r appendFormat:@"抓取到收藏: %lu 条\n", (unsigned long)items.count];
    for (NSInteger i = 0; i < MIN((NSInteger)items.count, 3); i++) {
        id item = items[i];
        [r appendFormat:@"\n-- item[%ld] 类=%@ --\n", (long)i, NSStringFromClass([item class])];
        [r appendString:WCFDumpObject(item)];
        [r appendFormat:@"  [我的解析] key=%@ type=%lld time=%llu title=%@\n",
            [[WCFStore shared] keyOfItem:item] ?: @"nil", (long long)WCFItemType(item), WCFItemTime(item), WCFItemTitle(item)];
        id list = WCFIvar(item, "_dataList");
        if ([list isKindOfClass:[NSArray class]] && [(NSArray *)list count]) {
            id d0 = [(NSArray *)list firstObject];
            [r appendFormat:@"  dataList[0] 类=%@:\n", NSStringFromClass([d0 class])];
            [r appendString:WCFDumpObject(d0)];
        }
    }
    // 每条收藏的数据段摘要（定位封面图/文件路径到底在哪个字段）
    [r appendString:@"\n-- 全部条目数据段摘要 --\n"];
    for (id item in items) {
        NSMutableArray *segs = [NSMutableArray array];
        id dl = WCFIvar(item, "_dataList");
        if ([dl isKindOfClass:[NSArray class]]) {
            for (id f in (NSArray *)dl) {
                NSMutableArray *flags = [NSMutableArray array];
                if (WCFIvarStr(f, "_sourceThumbPath")) [flags addObject:@"thumbPath"];
                if (WCFIvarStr(f, "_sourceDataPath")) [flags addObject:@"dataPath"];
                if (WCFIvarStr(f, "_sourceMiddleDataPath")) [flags addObject:@"midPath"];
                if (WCFIvarStr(f, "_cdnThumbUrl")) [flags addObject:@"cdnThumb"];
                if (WCFIvarStr(f, "_dataTitle")) [flags addObject:@"dataTitle"];
                if (WCFIvarStr(f, "_srcMsgContent")) [flags addObject:@"srcContent"];
                if (WCFIvarULong(f, "_duration") > 0) [flags addObject:@"hasDuration"];
                [segs addObject:[NSString stringWithFormat:@"{dt=%lld,fmt=%@,%@}", (long long)WCFIvarULong(f, "_dataType"), WCFIvarStr(f, "_dataFmt") ?: @"-", [flags componentsJoinedByString:@"+"]]];
            }
        }
        [r appendFormat:@"L%llu type=%lld: %@\n", WCFIvarULong(item, "_localId"), (long long)WCFItemType(item), [segs componentsJoinedByString:@" "]];
    }
    // FavoritesMgr 里和路径/文件有关的方法（找官方的取文件路径入口）
    @try {
        Class svcCls = NSClassFromString(@"MMServiceCenter");
        id center = nil;
        for (NSString *name in @[@"defaultCenter", @"sharedInstance", @"defaultServiceCenter"]) {
            SEL sel = NSSelectorFromString(name);
            if ([(id)svcCls respondsToSelector:sel]) { center = WCFMsg(svcCls, sel); if (center) break; }
        }
        id mgr = center ? WCFMsgArg(center, NSSelectorFromString(@"getService:"), NSClassFromString(@"FavoritesMgr")) : nil;
        if (mgr) {
            NSMutableArray *ms = [NSMutableArray array];
            Class c = [mgr class];
            for (int depth = 0; c && depth < 3; depth++, c = class_getSuperclass(c)) {
                unsigned int mc = 0;
                Method *mm = class_copyMethodList(c, &mc);
                for (unsigned int i = 0; i < mc; i++) {
                    NSString *sn = NSStringFromSelector(method_getName(mm[i]));
                    NSString *low = [sn lowercaseString];
                    if ([low containsString:@"path"] || [low containsString:@"thumb"] || [low containsString:@"fileurl"]) [ms addObject:sn];
                }
                if (mm) free(mm);
                if (c == [NSObject class]) break;
            }
            [r appendFormat:@"FavoritesMgr路径相关方法: %@\n", [ms componentsJoinedByString:@", "]];
            // 完整方法清单（3.7.3 起）：长按菜单的删除/置顶/星标/转发按真实方法名修准用
            NSMutableArray *all = [NSMutableArray array];
            Class cc = [mgr class];
            for (int depth = 0; cc && depth < 3; depth++, cc = class_getSuperclass(cc)) {
                unsigned int mc = 0;
                Method *mm = class_copyMethodList(cc, &mc);
                for (unsigned int i = 0; i < mc; i++) {
                    [all addObject:[NSString stringWithFormat:@"%@(a%u)", NSStringFromSelector(method_getName(mm[i])), method_getNumberOfArguments(mm[i])]];
                }
                if (mm) free(mm);
                if (cc == [NSObject class]) break;
            }
            [r appendFormat:@"FavoritesMgr全部方法: %@\n", [all componentsJoinedByString:@", "]];
        }
    } @catch (__unused id e) {}
    UIViewController *vc = gFavVC;
    if (vc) {
        [r appendFormat:@"\n收藏页VC: %@\n", NSStringFromClass([vc class])];
        NSMutableArray *ms = [NSMutableArray array];
        Class c = [vc class];
        for (int depth = 0; c && depth < 4; depth++, c = class_getSuperclass(c)) {
            unsigned int mc = 0;
            Method *mm = class_copyMethodList(c, &mc);
            for (unsigned int i = 0; i < mc; i++) {
                NSString *sn = NSStringFromSelector(method_getName(mm[i]));
                NSString *low = [sn lowercaseString];
                if ([low containsString:@"detail"] || [low containsString:@"open"] || [low containsString:@"select"] || [low containsString:@"fav"]) {
                    [ms addObject:[NSString stringWithFormat:@"%@(args=%u)", sn, method_getNumberOfArguments(mm[i])]];
                }
            }
            if (mm) free(mm);
            if (c == [UIViewController class]) break;
        }
        [r appendFormat:@"VC相关方法: %@\n", [ms componentsJoinedByString:@", "]];
        // 一键转发要用的状态（3.7.5）：VC 的全部变量 + 菜单控制器 + 转发逻辑对象
        [r appendString:@"VC全部变量:\n"];
        [r appendString:WCFDumpObject(vc)];
        id menuCtl = [vc respondsToSelector:NSSelectorFromString(@"favMenuController")] ? WCFMsg(vc, NSSelectorFromString(@"favMenuController")) : nil;
        [r appendFormat:@"favMenuController: %@\n", menuCtl ? NSStringFromClass([menuCtl class]) : @"nil"];
        if (menuCtl) {
            [r appendString:WCFDumpObject(menuCtl)];
            NSMutableArray *mms = [NSMutableArray array];
            Class mc2 = [menuCtl class];
            for (int depth = 0; mc2 && depth < 3; depth++, mc2 = class_getSuperclass(mc2)) {
                unsigned int mcnt = 0;
                Method *mm2 = class_copyMethodList(mc2, &mcnt);
                for (unsigned int i = 0; i < mcnt; i++) {
                    NSString *sn = NSStringFromSelector(method_getName(mm2[i]));
                    NSString *low = [sn lowercaseString];
                    if ([low containsString:@"forward"] || [low containsString:@"send"] || [low containsString:@"fav"] || [low containsString:@"item"] || [low containsString:@"menu"]) {
                        [mms addObject:[NSString stringWithFormat:@"%@(a%u)", sn, method_getNumberOfArguments(mm2[i])]];
                    }
                }
                if (mm2) free(mm2);
                if (mc2 == [NSObject class]) break;
            }
            [r appendFormat:@"菜单控制器相关方法: %@\n", [mms componentsJoinedByString:@", "]];
        }
        id mgr = WCFFavMgr();
        id fwdLogic = (mgr && [mgr respondsToSelector:NSSelectorFromString(@"forwardLogic")]) ? WCFMsg(mgr, NSSelectorFromString(@"forwardLogic")) : nil;
        [r appendFormat:@"forwardLogic: %@\n", fwdLogic ? NSStringFromClass([fwdLogic class]) : @"nil"];
        if (fwdLogic) [r appendString:WCFDumpObject(fwdLogic)];
        id dc = WCFDataControllerOf(vc);
        [r appendFormat:@"数据控制器: %@\n", dc ? NSStringFromClass([dc class]) : @"未找到"];
        if (dc) {
            [r appendString:WCFDumpObject(dc)];
            NSMutableArray *all = [NSMutableArray array];
            Class cc = [dc class];
            for (int depth = 0; cc && depth < 3; depth++, cc = class_getSuperclass(cc)) {
                unsigned int mc = 0;
                Method *mm = class_copyMethodList(cc, &mc);
                for (unsigned int i = 0; i < mc; i++) {
                    [all addObject:[NSString stringWithFormat:@"%@(a%u)", NSStringFromSelector(method_getName(mm[i])), method_getNumberOfArguments(mm[i])]];
                }
                if (mm) free(mm);
                if (cc == [NSObject class]) break;
            }
            [r appendFormat:@"数据控制器全部方法: %@\n", [all componentsJoinedByString:@", "]];
        }
        UIView *list = WCFNativeListView(vc.view);
        if (list) {
            BOOL isTable = [list isKindOfClass:[UITableView class]];
            id ds = isTable ? [(UITableView *)list dataSource] : [(UICollectionView *)list dataSource];
            id del = isTable ? [(UITableView *)list delegate] : [(UICollectionView *)list delegate];
            [r appendFormat:@"原生列表: %@ dataSource=%@ delegate=%@\n", NSStringFromClass([list class]),
                ds ? NSStringFromClass([ds class]) : @"nil", del ? NSStringFromClass([del class]) : @"nil"];
            @try {
                UIScrollView *svw = (UIScrollView *)list;
                [r appendFormat:@"列表inset: content(t=%.0f,b=%.0f) adjusted(t=%.0f,b=%.0f)\n",
                    svw.contentInset.top, svw.contentInset.bottom, svw.adjustedContentInset.top, svw.adjustedContentInset.bottom];
                if ([list isKindOfClass:[UITableView class]]) {
                    UIView *hv = [(UITableView *)list tableHeaderView];
                    [r appendFormat:@"tableHeaderView: %@ h=%.0f\n", hv ? NSStringFromClass([hv class]) : @"nil", hv ? hv.bounds.size.height : 0.0];
                }
                id arrFav = ds ? WCFIvar(ds, "m_arrFavItem") : nil;
                [r appendFormat:@"m_arrFavItem计数: %lu\n", [arrFav isKindOfClass:[NSArray class]] ? (unsigned long)[(NSArray *)arrFav count] : 0UL];
                SEL nbSel = NSSelectorFromString(@"favNavigationBottom");
                if ([vc respondsToSelector:nbSel]) {
                    double nb = ((double (*)(id, SEL))objc_msgSend)(vc, nbSel);
                    [r appendFormat:@"favNavigationBottom=%.1f\n", nb];
                }
            } @catch (__unused id e) {}
            @try {
                NSMutableArray *rows = [NSMutableArray array];
                if (isTable) {
                    UITableView *tv = (UITableView *)list;
                    NSInteger secs = [ds respondsToSelector:@selector(numberOfSectionsInTableView:)] ? [ds numberOfSectionsInTableView:tv] : 1;
                    for (NSInteger s = 0; s < secs; s++) [rows addObject:@([ds tableView:tv numberOfRowsInSection:s])];
                } else {
                    UICollectionView *cv = (UICollectionView *)list;
                    NSInteger secs = [ds respondsToSelector:@selector(numberOfSectionsInCollectionView:)] ? [ds numberOfSectionsInCollectionView:cv] : 1;
                    for (NSInteger s = 0; s < secs; s++) [rows addObject:@([ds collectionView:cv numberOfItemsInSection:s])];
                }
                [r appendFormat:@"数据源分区行数: %@\n", [rows componentsJoinedByString:@", "]];
            } @catch (__unused id e) { [r appendString:@"数据源行数读取失败\n"]; }
            NSArray *secs2 = WCFSectionsFromObject(dc) ?: WCFSectionsFromObject(vc);
            if (secs2) {
                NSMutableArray *cnts = [NSMutableArray array];
                for (NSArray *a in secs2) [cnts addObject:@(a.count)];
                [r appendFormat:@"我找到的控制器数组分区计数: %@\n", [cnts componentsJoinedByString:@", "]];
            } else {
                [r appendString:@"我找到的控制器数组: 无\n"];
            }
        } else {
            [r appendString:@"原生列表: 未找到\n"];
        }
    } else {
        [r appendString:@"\n（还没打开过收藏页，VC 结构未采集；先打开一次收藏页再导出会更全）\n"];
    }
    // 封面定位：FavoritesMgr 的受保护数据路径 + 沙盒目录结构 + 已找到的封面文件
    @try {
        Class svcCls = NSClassFromString(@"MMServiceCenter");
        id center = nil;
        for (NSString *name in @[@"defaultCenter", @"sharedInstance", @"defaultServiceCenter"]) {
            SEL sel = NSSelectorFromString(name);
            if ([(id)svcCls respondsToSelector:sel]) { center = WCFMsg(svcCls, sel); if (center) break; }
        }
        id mgr = center ? WCFMsgArg(center, NSSelectorFromString(@"getService:"), NSClassFromString(@"FavoritesMgr")) : nil;
        if (mgr && [mgr respondsToSelector:NSSelectorFromString(@"favoritesRecoveryProtectedDataPaths")]) {
            id paths = WCFMsg(mgr, NSSelectorFromString(@"favoritesRecoveryProtectedDataPaths"));
            NSString *pd = [paths description] ?: @"(空)";
            if (pd.length > 600) pd = [[pd substringToIndex:600] stringByAppendingString:@"…"];
            [r appendFormat:@"FavoritesMgr受保护路径: %@\n", pd];
        }
    } @catch (__unused id e) {}
    @try {
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
        NSMutableArray *lines = [NSMutableArray array];
        for (NSString *sub in [fm contentsOfDirectoryAtPath:docs error:nil]) {
            if (lines.count > 70) break;
            NSString *p = [docs stringByAppendingPathComponent:sub];
            BOOL isDir = NO;
            [fm fileExistsAtPath:p isDirectory:&isDir];
            if (!isDir) { [lines addObject:sub]; continue; }
            NSArray *inner = [fm contentsOfDirectoryAtPath:p error:nil];
            [lines addObject:[NSString stringWithFormat:@"%@/ (%lu 项)", sub, (unsigned long)inner.count]];
            NSUInteger shown = 0;
            for (NSString *s2 in inner) {
                if (shown++ > 5) break;
                [lines addObject:[NSString stringWithFormat:@"  %@/", s2]];
            }
        }
        [r appendFormat:@"Documents目录: %@\n", [lines componentsJoinedByString:@" | "]];
    } @catch (__unused id e) {}
    if (gThumbFiles.count) {
        NSMutableArray *tl = [NSMutableArray array];
        for (NSString *k in gThumbFiles) {
            id v = gThumbFiles[k];
            [tl addObject:[NSString stringWithFormat:@"%@→%@", [k substringToIndex:MIN((NSUInteger)8, k.length)], [v isKindOfClass:[NSString class]] ? [(NSString *)v lastPathComponent] : @"未找到"]];
        }
        [r appendFormat:@"封面文件搜索结果: %@\n", [tl componentsJoinedByString:@", "]];
    } else {
        [r appendString:@"封面文件搜索结果: （还没触发搜索，先滑动一下列表再导出）\n"];
    }
    return r;
}

#pragma mark - 分组管理（设置页子页）

@interface WCFGroupManagerViewController () <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) UITableView *table;
@end

@implementation WCFGroupManagerViewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"管理分组";
    self.view.backgroundColor = [UIColor systemBackgroundColor];
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"新建" style:UIBarButtonItemStylePlain
                                        target:self action:@selector(newGroup)];
    self.table = [[UITableView alloc] initWithFrame:self.view.bounds style:UITableViewStyleInsetGrouped];
    self.table.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.table.dataSource = self; self.table.delegate = self;
    [self.view addSubview:self.table];
}
- (NSInteger)countOfGroup:(NSString *)g {
    NSInteger n = 0;
    for (NSString *v in [WCFStore shared].map.allValues) if ([v isEqualToString:g]) n++;
    return n;
}
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s { return (NSInteger)[WCFStore shared].groups.count; }
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *c = [tv dequeueReusableCellWithIdentifier:@"g"];
    if (!c) c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:@"g"];
    NSString *g = [WCFStore shared].groups[ip.row];
    c.textLabel.text = g;
    c.detailTextLabel.text = [NSString stringWithFormat:@"%ld 条", (long)[self countOfGroup:g]];
    return c;
}
- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    NSString *old = [WCFStore shared].groups[ip.row];
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"重命名分组" message:nil preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) { tf.text = old; }];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [ac addAction:[UIAlertAction actionWithTitle:@"保存" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *name = [ac.textFields.firstObject.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (!name.length || [name isEqualToString:old]) return;
        WCFStore *st = [WCFStore shared];
        [st.groups replaceObjectAtIndex:ip.row withObject:name];
        for (NSString *k in [st.map allKeys]) if ([st.map[k] isEqualToString:old]) st.map[k] = name;
        [st save];
        [self.table reloadData];
    }]];
    [self presentViewController:ac animated:YES completion:nil];
}
- (UISwipeActionsConfiguration *)tableView:(UITableView *)tv trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)ip {
    UIContextualAction *del = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive
        title:@"删除" handler:^(UIContextualAction *act, UIView *v, void (^done)(BOOL)) {
            WCFStore *st = [WCFStore shared];
            NSString *g = st.groups[ip.row];
            [st.groups removeObjectAtIndex:ip.row];
            for (NSString *k in [st.map allKeys]) if ([st.map[k] isEqualToString:g]) [st.map removeObjectForKey:k];
            [st save];
            [self.table reloadData];
            done(YES);
        }];
    return [UISwipeActionsConfiguration configurationWithActions:@[del]];
}
- (void)newGroup {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"新建分组" message:nil preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) { tf.placeholder = @"分组名"; }];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [ac addAction:[UIAlertAction actionWithTitle:@"创建" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *name = [ac.textFields.firstObject.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (!name.length) return;
        WCFStore *st = [WCFStore shared];
        if (![st.groups containsObject:name]) { [st.groups addObject:name]; [st save]; }
        [self.table reloadData];
    }]];
    [self presentViewController:ac animated:YES completion:nil];
}
@end

#pragma mark - 设置页（控制台风格，仿 WCGlass）

@interface WCFSwitch : UIControl
@property (nonatomic, assign) BOOL on;
@property (nonatomic, copy) void (^onToggle)(BOOL on);
@end
@implementation WCFSwitch { UIView *_knob; }
- (instancetype)init {
    self = [super initWithFrame:CGRectMake(0, 0, 56, 32)];
    if (self) {
        self.layer.cornerRadius = 16;
        self.backgroundColor = [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *tc) {
            return tc.userInterfaceStyle == UIUserInterfaceStyleDark ? [UIColor colorWithWhite:0.25 alpha:1] : [UIColor colorWithWhite:0 alpha:0.16];
        }];
        _knob = [[UIView alloc] initWithFrame:CGRectMake(3, 3, 26, 26)];
        _knob.backgroundColor = [UIColor whiteColor];
        _knob.layer.cornerRadius = 13;
        _knob.layer.shadowColor = [UIColor blackColor].CGColor;
        _knob.layer.shadowOpacity = 0.3;
        _knob.layer.shadowOffset = CGSizeMake(0, 1);
        [self addSubview:_knob];
        [self addTarget:self action:@selector(tapped) forControlEvents:UIControlEventTouchUpInside];
    }
    return self;
}
- (void)setOn:(BOOL)on { [self setOn:on animated:NO]; }
- (void)setOn:(BOOL)on animated:(BOOL)anim {
    _on = on;
    void (^blk)(void) = ^{
        self.backgroundColor = on ? [UIColor colorWithRed:0.35 green:0.75 blue:0.95 alpha:1]
                                  : [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *tc) {
                                        return tc.userInterfaceStyle == UIUserInterfaceStyleDark ? [UIColor colorWithWhite:0.25 alpha:1] : [UIColor colorWithWhite:0 alpha:0.16];
                                    }];
        _knob.frame = CGRectMake(on ? 27 : 3, 3, 26, 26);
        _knob.backgroundColor = on ? [UIColor colorWithRed:1.0 green:0.85 blue:0.35 alpha:1]
                                   : [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *tc) {
                                        return tc.userInterfaceStyle == UIUserInterfaceStyleDark ? [UIColor colorWithWhite:0.85 alpha:1] : [UIColor whiteColor];
                                    }];
    };
    if (anim) [UIView animateWithDuration:0.22 animations:blk]; else blk();
}
- (void)tapped { [self setOn:!_on animated:YES]; if (self.onToggle) self.onToggle(_on); }
@end

@interface WCFSettingsViewController () <UITextFieldDelegate>
@property (nonatomic, strong) UIScrollView *scroll;
@property (nonatomic, copy) NSString *query;
@end

@implementation WCFSettingsViewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"收藏分组";
    // 跟随系统外观：深色用原来的控制台黑，浅色换成浅灰底+白卡
    self.view.backgroundColor = [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *tc) {
        return tc.userInterfaceStyle == UIUserInterfaceStyleDark
            ? [UIColor colorWithRed:0.03 green:0.03 blue:0.04 alpha:1]
            : [UIColor colorWithWhite:0.96 alpha:1];
    }];
    self.scroll = [[UIScrollView alloc] initWithFrame:self.view.bounds];
    self.scroll.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:self.scroll];
    [self render];
}
- (void)viewWillAppear:(BOOL)animated { [super viewWillAppear:animated]; [self render]; }
- (void)traitCollectionDidChange:(UITraitCollection *)prev {
    [super traitCollectionDidChange:prev];
    // 系统切换深/浅色时整页重刷一遍（各控件颜色在 render 时按当前外观取）
    if (self.isViewLoaded && [self.traitCollection hasDifferentColorAppearanceComparedToTraitCollection:prev]) [self render];
}
- (BOOL)wcfDark { return self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark; }
- (UIColor *)cardColor { return [self wcfDark] ? [UIColor colorWithWhite:1 alpha:0.055] : [UIColor whiteColor]; }
- (UIColor *)dimColor  { return [self wcfDark] ? [UIColor colorWithWhite:1 alpha:0.45] : [UIColor colorWithWhite:0 alpha:0.45]; }
- (UIColor *)mainColor { return [self wcfDark] ? [UIColor whiteColor] : [UIColor colorWithWhite:0.07 alpha:1]; }
- (UIColor *)sepColor  { return [self wcfDark] ? [UIColor colorWithWhite:1 alpha:0.07] : [UIColor colorWithWhite:0 alpha:0.07]; }

- (void)render {
    for (UIView *v in [self.scroll.subviews copy]) [v removeFromSuperview];
    CGFloat W = self.view.bounds.size.width;
    CGFloat margin = 16, cardW = W - margin * 2;
    CGFloat y = 14;
    NSString *q = self.query ?: @"";

    UIView *search = [[UIView alloc] initWithFrame:CGRectMake(margin, y, cardW, 52)];
    search.backgroundColor = [self cardColor];
    search.layer.cornerRadius = 16;
    UILabel *mag = [[UILabel alloc] initWithFrame:CGRectMake(14, 0, 26, 52)];
    mag.text = @"🔍"; mag.font = [UIFont systemFontOfSize:15];
    [search addSubview:mag];
    UITextField *tf = [[UITextField alloc] initWithFrame:CGRectMake(44, 0, cardW - 150, 52)];
    tf.placeholder = @"搜索插件设置";
    tf.text = self.query;
    tf.textColor = [self mainColor];
    tf.font = [UIFont systemFontOfSize:15];
    tf.delegate = self;
    [tf addTarget:self action:@selector(searchChanged:) forControlEvents:UIControlEventEditingChanged];
    [search addSubview:tf];
    UILabel *pill = [[UILabel alloc] initWithFrame:CGRectMake(cardW - 104, 13, 90, 26)];
    pill.text = @"页面 › 分区";
    pill.font = [UIFont systemFontOfSize:12];
    pill.textColor = [self dimColor];
    pill.textAlignment = NSTextAlignmentCenter;
    pill.backgroundColor = [self sepColor];
    pill.layer.cornerRadius = 8; pill.clipsToBounds = YES;
    [search addSubview:pill];
    [self.scroll addSubview:search];
    y += 52 + 14;

    UIView *stat = [[UIView alloc] initWithFrame:CGRectMake(margin, y, cardW, 76)];
    stat.backgroundColor = [self cardColor];
    stat.layer.cornerRadius = 18;
    NSArray *cols = @[
        @[@"插件", WCFEnabled() ? @"已开启" : @"已关闭"],
        @[@"分组", [NSString stringWithFormat:@"%ld 个", (long)[WCFStore shared].groups.count]],
        @[@"容量", WCFCapacityText()],
        @[@"版本", @"3.7.11"],
    ];
    CGFloat cw = cardW / 4.0;
    for (NSInteger i = 0; i < 4; i++) {
        UILabel *k = [[UILabel alloc] initWithFrame:CGRectMake(i * cw + 16, 12, cw - 20, 18)];
        k.text = cols[i][0]; k.font = [UIFont systemFontOfSize:12]; k.textColor = [self dimColor];
        [stat addSubview:k];
        UILabel *v = [[UILabel alloc] initWithFrame:CGRectMake(i * cw + 16, 36, cw - 20, 24)];
        v.text = cols[i][1]; v.font = [UIFont systemFontOfSize:17 weight:UIFontWeightMedium]; v.textColor = [self mainColor];
        [stat addSubview:v];
        if (i) {
            UIView *line = [[UIView alloc] initWithFrame:CGRectMake(i * cw, 14, 1, 48)];
            line.backgroundColor = [self sepColor];
            [stat addSubview:line];
        }
    }
    [self.scroll addSubview:stat];
    y += 76 + 22;

    NSArray *sections = @[
        @{@"title": @"总览", @"rows": @[
            @{@"icon": @"✦", @"title": @"总开关", @"type": @"switch", @"key": @"WCFEnabled"},
            @{@"icon": @"▣", @"title": @"收藏页显示分组栏", @"type": @"switch", @"key": @"WCFShowButton"},
            @{@"icon": @"#", @"title": @"分组栏显示数量", @"type": @"switch", @"key": @"WCFShowCount"},
        ]},
        @{@"title": @"分组管理", @"rows": @[
            @{@"icon": @"🗂", @"title": @"管理分组", @"detail": [NSString stringWithFormat:@"共 %ld 个分组", (long)[WCFStore shared].groups.count], @"type": @"chevron", @"act": @"manage"},
            @{@"icon": @"⤴", @"title": @"导出分组数据", @"detail": @"复制为 JSON", @"type": @"chevron", @"act": @"export"},
            @{@"icon": @"📋", @"title": @"导出诊断信息", @"detail": @"复制结构数据", @"type": @"chevron", @"act": @"diag"},
            @{@"icon": @"🗑", @"title": @"清空全部分组", @"detail": @"不可恢复", @"type": @"danger", @"act": @"clear"},
        ]},
        @{@"title": @"关于", @"rows": @[
            @{@"icon": @"ⓘ", @"title": @"使用说明", @"detail": @"长按收藏归组", @"type": @"chevron", @"act": @"help"},
            @{@"icon": @"✓", @"title": @"版本", @"detail": @"3.7.11", @"type": @"value"},
        ]},
    ];

    for (NSDictionary *sec in sections) {
        NSMutableArray *rows = [NSMutableArray array];
        for (NSDictionary *r in sec[@"rows"]) {
            if (q.length && ![r[@"title"] containsString:q]) continue;
            [rows addObject:r];
        }
        if (!rows.count) continue;
        UILabel *h = [[UILabel alloc] initWithFrame:CGRectMake(margin + 4, y, cardW - 60, 22)];
        h.text = sec[@"title"];
        h.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
        h.textColor = [self mainColor];
        [self.scroll addSubview:h];
        UILabel *cnt = [[UILabel alloc] initWithFrame:CGRectMake(W - margin - 44, y, 40, 22)];
        cnt.text = [NSString stringWithFormat:@"%02ld", (long)rows.count];
        cnt.font = [UIFont systemFontOfSize:13];
        cnt.textColor = [self dimColor];
        cnt.textAlignment = NSTextAlignmentRight;
        [self.scroll addSubview:cnt];
        y += 30;

        CGFloat rowH = 58;
        UIView *card = [[UIView alloc] initWithFrame:CGRectMake(margin, y, cardW, rowH * rows.count)];
        card.backgroundColor = [self cardColor];
        card.layer.cornerRadius = 18;
        card.clipsToBounds = YES;
        [self.scroll addSubview:card];
        for (NSInteger i = 0; i < (NSInteger)rows.count; i++) {
            NSDictionary *r = rows[i];
            CGFloat ry = i * rowH;
            UILabel *ic = [[UILabel alloc] initWithFrame:CGRectMake(16, ry, 30, rowH)];
            ic.text = r[@"icon"]; ic.font = [UIFont systemFontOfSize:17]; ic.textColor = [self mainColor];
            [card addSubview:ic];
            UILabel *t = [[UILabel alloc] initWithFrame:CGRectMake(52, ry, cardW - 200, rowH)];
            t.text = r[@"title"]; t.font = [UIFont systemFontOfSize:16]; t.textColor = [self mainColor];
            if ([r[@"type"] isEqualToString:@"danger"]) t.textColor = [UIColor systemRedColor];
            [card addSubview:t];
            if ([r[@"type"] isEqualToString:@"switch"]) {
                WCFSwitch *sw = [[WCFSwitch alloc] init];
                sw.frame = CGRectMake(cardW - 72, ry + (rowH - 32) / 2, 56, 32);
                sw.on = WCFPref(r[@"key"], YES);
                __weak typeof(self) ws = self;
                sw.onToggle = ^(BOOL on) {
                    WCFSetPref(r[@"key"], on);
                    if ([r[@"key"] isEqualToString:@"WCFEnabled"]) [ws render];
                };
                [card addSubview:sw];
            } else {
                NSString *det = r[@"detail"] ?: @"";
                UILabel *dl = [[UILabel alloc] initWithFrame:CGRectMake(cardW / 2 - 20, ry, cardW / 2 - 26, rowH)];
                dl.text = det; dl.font = [UIFont systemFontOfSize:13]; dl.textColor = [self dimColor];
                dl.textAlignment = NSTextAlignmentRight;
                [card addSubview:dl];
                if ([r[@"type"] isEqualToString:@"chevron"] || [r[@"type"] isEqualToString:@"danger"]) {
                    UILabel *ch = [[UILabel alloc] initWithFrame:CGRectMake(cardW - 30, ry, 16, rowH)];
                    ch.text = @"›"; ch.font = [UIFont systemFontOfSize:20]; ch.textColor = [self dimColor];
                    [card addSubview:ch];
                }
                if (r[@"act"]) {
                    UIButton *hit = [UIButton buttonWithType:UIButtonTypeCustom];
                    hit.frame = CGRectMake(0, ry, cardW, rowH);
                    hit.accessibilityIdentifier = r[@"act"];
                    [hit addTarget:self action:@selector(onRowTap:) forControlEvents:UIControlEventTouchUpInside];
                    [card addSubview:hit];
                }
            }
            if (i < (NSInteger)rows.count - 1) {
                UIView *sep = [[UIView alloc] initWithFrame:CGRectMake(52, ry + rowH - 1, cardW - 52, 1)];
                sep.backgroundColor = [self sepColor];
                [card addSubview:sep];
            }
        }
        y += rowH * rows.count + 22;
    }

    UILabel *foot = [[UILabel alloc] initWithFrame:CGRectMake(margin, y, cardW, 20)];
    foot.text = @"收藏分组 · 数据仅保存在本机";
    foot.font = [UIFont systemFontOfSize:12];
    foot.textColor = [self dimColor];
    foot.textAlignment = NSTextAlignmentCenter;
    [self.scroll addSubview:foot];
    y += 40;
    self.scroll.contentSize = CGSizeMake(W, y);
}

- (void)searchChanged:(UITextField *)tf {
    self.query = tf.text;
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(render) object:nil];
    [self performSelector:@selector(render) withObject:nil afterDelay:0.35];
}
- (BOOL)textFieldShouldReturn:(UITextField *)tf { [tf resignFirstResponder]; return YES; }

- (void)onRowTap:(UIButton *)sender {
    NSString *act = sender.accessibilityIdentifier;
    WCFStore *st = [WCFStore shared];
    if ([act isEqualToString:@"manage"]) {
        [self.navigationController pushViewController:[WCFGroupManagerViewController new] animated:YES];
    } else if ([act isEqualToString:@"export"]) {
        NSDictionary *d = @{@"groups": st.groups ?: @[], @"map": st.map ?: @{}};
        NSData *data = [NSJSONSerialization dataWithJSONObject:d options:NSJSONWritingPrettyPrinted error:nil];
        NSString *json = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"{}";
        [UIPasteboard generalPasteboard].string = json;
        [self alert:@"已导出" msg:@"分组数据已复制为 JSON，可粘贴保存。"];
    } else if ([act isEqualToString:@"diag"]) {
        [UIPasteboard generalPasteboard].string = WCFBuildDiagnostic();
        [self alert:@"诊断信息已复制" msg:@"回到和我的聊天里，把内容粘贴发给我，我就能看到你这版微信收藏页的真实结构，一次修准。"];
    } else if ([act isEqualToString:@"clear"]) {
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"清空全部分组？" message:@"所有分组和归类记录都会删除，收藏本身不受影响。" preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        [ac addAction:[UIAlertAction actionWithTitle:@"清空" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
            [st.groups removeAllObjects];
            [st.map removeAllObjects];
            [st save];
            [self render];
        }]];
        [self presentViewController:ac animated:YES completion:nil];
    } else if ([act isEqualToString:@"help"]) {
        [self alert:@"使用说明" msg:@"1. 打开微信「我 → 收藏」：顶部搜索+类型标签，底部胶囊栏切分组；\n2. 点一条收藏直接打开；长按弹出菜单（发送给朋友/加入分组/编辑标签/置顶/星标/删除）；\n3. 左滑一条收藏也有删除/加入分组/置顶按钮；\n4. 底栏「多选」可批量勾选后加入分组、存相册或删除；\n5. 长按分组栏上的分组名可以改名或删除；「＋ 新建」建新组。\n分组数据只存在本机，不会上传。"];
    }
}
- (void)alert:(NSString *)t msg:(NSString *)m {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:t message:m preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}
@end

#pragma mark - 注册到插件收纳（WCPluginsMgr）

static void WCFRegisterToPluginMgr(void) {
    Class mgrCls = NSClassFromString(@"WCPluginsMgr");
    if (!mgrCls) return;
    id mgr = nil;
    for (NSString *name in @[@"sharedInstance", @"defaultCenter", @"sharedMgr"]) {
        SEL sel = NSSelectorFromString(name);
        if ([(id)mgrCls respondsToSelector:sel]) { mgr = WCFMsg(mgrCls, sel); if (mgr) break; }
    }
    if (!mgr) return;
    NSString *title = @"收藏分组";
    NSString *version = @"3.7.11";
    NSString *ctrl = @"WCFSettingsViewController";
    SEL s1 = NSSelectorFromString(@"registerControllerWithTitle:version:controller:");
    if ([mgr respondsToSelector:s1]) {
        ((void (*)(id, SEL, id, id, id))objc_msgSend)(mgr, s1, title, version, ctrl);
        return;
    }
    SEL s2 = NSSelectorFromString(@"registerPluginWithTitle:version:controller:");
    if ([mgr respondsToSelector:s2]) {
        ((void (*)(id, SEL, id, id, id))objc_msgSend)(mgr, s2, title, version, ctrl);
        return;
    }
    SEL s3 = NSSelectorFromString(@"registerControllerWithTitle:version:controllerClass:");
    if ([mgr respondsToSelector:s3]) {
        ((void (*)(id, SEL, id, id, id))objc_msgSend)(mgr, s3, title, version, NSClassFromString(ctrl));
        return;
    }
}

#pragma mark - 注入

@interface UIViewController (WCFGroups)
@end
@implementation UIViewController (WCFGroups)
@end

static void WCFSWizzle(Class cls, SEL orig, SEL repl) {
    Method m1 = class_getInstanceMethod(cls, orig);
    Method m2 = class_getInstanceMethod(cls, repl);
    if (m1 && m2) method_exchangeImplementations(m1, m2);
}

@interface NSObject (WCFHook)
@end
@implementation NSObject (WCFHook)
- (void)wcf_viewDidAppear:(BOOL)animated {
    [self wcf_viewDidAppear:animated];
    @try {
        if ([self isKindOfClass:[UIViewController class]]) {
            NSString *name = NSStringFromClass([self class]);
            if ([name containsString:@"FavoritesViewController"]) {
                gFavVC = (UIViewController *)self;
                WCFInstallBar((UIViewController *)self);
                WCFInstallNativeHooks((UIViewController *)self);
                // 回到收藏页时刷新数据（新收藏/归组变化）
                WCFApplyFilterUI((UIViewController *)self);
            }
        }
    } @catch (__unused id e) {}
}
- (void)wcf_viewDidLayoutSubviews {
    [self wcf_viewDidLayoutSubviews];
    @try {
        if ([self isKindOfClass:[UIViewController class]]) {
            NSString *name = NSStringFromClass([self class]);
            if ([name containsString:@"FavoritesViewController"]) {
                WCFInstallBar((UIViewController *)self);
                WCFLayoutBar((UIViewController *)self);
            }
        }
    } @catch (__unused id e) {}
}
@end

__attribute__((constructor)) static void WCFInit(void) {
    @autoreleasepool {
        dispatch_async(dispatch_get_main_queue(), ^{
            WCFSWizzle([UIViewController class],
                       @selector(viewDidAppear:),
                       @selector(wcf_viewDidAppear:));
            WCFSWizzle([UIViewController class],
                       @selector(viewDidLayoutSubviews),
                       @selector(wcf_viewDidLayoutSubviews));
            WCFRegisterToPluginMgr();
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ WCFRegisterToPluginMgr(); });
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ WCFRegisterToPluginMgr(); });
        });
    }
}
