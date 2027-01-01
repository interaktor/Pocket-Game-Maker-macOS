// PGM Studio —— 素材浏览器（第一阶段）
// 列出工程里的背景/立绘/音乐，显示缩略图，点击生成对应指令并复制。
#import <Cocoa/Cocoa.h>
#import <ImageIO/ImageIO.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreText/CoreText.h>

static const CGFloat kThumbW = 128, kThumbH = 90;

// 图片选择面板的过滤：优先用 macOS 11 起的 UTI 接口；UTType 走运行期取，
// 这样旧系统上不会因为链了 UniformTypeIdentifiers 而启动失败
static void restrictToImages(NSOpenPanel *op) {
    if (@available(macOS 11.0, *)) {
        Class ut = NSClassFromString(@"UTType");
        NSMutableArray *types = [NSMutableArray array];
        for (NSString *ident in @[@"public.png", @"public.jpeg"]) {
            id t = [ut performSelector:@selector(typeWithIdentifier:) withObject:ident];
            if (t) [types addObject:t];
        }
        if (types.count) {
            op.allowedContentTypes = types;
            return;
        }
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    op.allowedFileTypes = @[@"png", @"jpg", @"jpeg"];
#pragma clang diagnostic pop
}

static BOOL validLeafName(NSString *name) {
    if (!name.length || [name isEqualToString:@"."] || [name isEqualToString:@".."])
        return NO;
    NSCharacterSet *bad = [NSCharacterSet characterSetWithCharactersInString:@"/:\\\0"];
    if ([name rangeOfCharacterFromSet:bad].location != NSNotFound)
        return NO;
    return [name rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location == NSNotFound;
}

@interface AssetItem : NSObject
@property (copy) NSString *name;      // 文件名
@property (copy) NSString *path;      // 完整路径
@property (copy) NSString *command;   // 要插入剧本的指令
@property (strong) NSImage *thumb;
@end
@implementation AssetItem @end

static NSData *cropAndScale(NSString *path, NSRect cropRect, NSSize target) {
    CGImageSourceRef src = CGImageSourceCreateWithURL(
        (__bridge CFURLRef)[NSURL fileURLWithPath:path], NULL);
    if (!src) return nil;
    CGImageRef full = CGImageSourceCreateImageAtIndex(src, 0, NULL);
    CFRelease(src);
    if (!full) return nil;
    CGImageRef piece = NULL;
    if (cropRect.size.width > 0 && cropRect.size.height > 0)
        piece = CGImageCreateWithImageInRect(full, cropRect);
    CGImageRef use = piece ? piece : full;
    size_t w = (size_t)target.width, h = (size_t)target.height;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(NULL, w, h, 8, w * 4, cs,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(cs);
    if (!ctx) { if (piece) CGImageRelease(piece); CGImageRelease(full); return nil; }
    CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
    CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), use);
    CGImageRef out = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    if (piece) CGImageRelease(piece);
    CGImageRelease(full);
    if (!out) return nil;
    NSMutableData *md = [NSMutableData data];
    CGImageDestinationRef dst = CGImageDestinationCreateWithData(
        (__bridge CFMutableDataRef)md, (__bridge CFStringRef)@"public.png", 1, NULL);
    if (!dst) { CGImageRelease(out); return nil; }
    CGImageDestinationAddImage(dst, out, NULL);
    CGImageDestinationFinalize(dst);
    CFRelease(dst);
    CGImageRelease(out);
    return md;
}

static NSSize imageSizeAtPath(NSString *path) {
    CGImageSourceRef src = CGImageSourceCreateWithURL(
        (__bridge CFURLRef)[NSURL fileURLWithPath:path], NULL);
    if (!src) return NSZeroSize;
    NSDictionary *p = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src, 0, NULL));
    CFRelease(src);
    return NSMakeSize([p[(id)kCGImagePropertyPixelWidth] doubleValue],
                      [p[(id)kCGImagePropertyPixelHeight] doubleValue]);
}

// PSP 的 ICON0 / PIC1 要求精确尺寸，这里等比缩放后写成 PNG
// 先写临时文件再 rename 覆盖：中途失败也不会丢掉原来的素材
static BOOL replaceFileWithData(NSString *dst, NSData *data) {
    if (!data) return NO;
    NSString *dir = [dst stringByDeletingLastPathComponent];
    NSString *tmp = [dir stringByAppendingPathComponent:
        [NSString stringWithFormat:@".pgm-tmp-%@", NSUUID.UUID.UUIDString]];
    if (![data writeToFile:tmp atomically:YES]) return NO;
    if (rename(tmp.fileSystemRepresentation, dst.fileSystemRepresentation) != 0) {
        [NSFileManager.defaultManager removeItemAtPath:tmp error:NULL];
        return NO;
    }
    return YES;
}

// 同理，覆盖式拷贝也走临时文件
static BOOL replaceFileWithCopy(NSString *src, NSString *dst) {
    NSData *d = [NSData dataWithContentsOfFile:src];
    return replaceFileWithData(dst, d);
}

static BOOL saveScaledPNG(NSString *src, NSSize target, NSString *dst) {
    CGImageSourceRef s = CGImageSourceCreateWithURL(
        (__bridge CFURLRef)[NSURL fileURLWithPath:src], NULL);
    if (!s) return NO;
    CGImageRef img = CGImageSourceCreateImageAtIndex(s, 0, NULL);
    CFRelease(s);
    if (!img) return NO;
    size_t w = (size_t)target.width, h = (size_t)target.height;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(NULL, w, h, 8, w * 4, cs,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(cs);
    if (!ctx) { CGImageRelease(img); return NO; }
    CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
    CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), img);
    CGImageRelease(img);
    CGImageRef out = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    if (!out) return NO;
    CGImageDestinationRef d = CGImageDestinationCreateWithURL(
        (__bridge CFURLRef)[NSURL fileURLWithPath:dst],
        (__bridge CFStringRef)@"public.png", 1, NULL);
    if (!d) { CGImageRelease(out); return NO; }
    CGImageDestinationAddImage(d, out, NULL);
    BOOL ok = CGImageDestinationFinalize(d);
    CFRelease(d);
    CGImageRelease(out);
    return ok;
}


@interface PGMFlippedView : NSView
@property (copy) void (^onFileDrop)(NSArray<NSURL *> *urls);
@end
@implementation PGMFlippedView
- (BOOL)isFlipped { return YES; }
- (instancetype)initWithFrame:(NSRect)f {
    if ((self = [super initWithFrame:f]))
        [self registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
    return self;
}
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)info {
    return self.onFileDrop ? NSDragOperationCopy : NSDragOperationNone;
}
- (BOOL)performDragOperation:(id<NSDraggingInfo>)info {
    if (!self.onFileDrop) return NO;
    NSArray<NSURL *> *urls = [info.draggingPasteboard
        readObjectsForClasses:@[NSURL.class]
                      options:@{ NSPasteboardURLReadingFileURLsOnlyKey: @YES }];
    if (urls.count) self.onFileDrop(urls);
    return YES;
}
@end

@interface PGMDivider : NSView
@property (copy) void (^onDrag)(CGFloat xInSuperview);
@end
@implementation PGMDivider
- (void)resetCursorRects {
    [self addCursorRect:self.bounds cursor:NSCursor.resizeLeftRightCursor];
}
- (void)drawRect:(NSRect)dirty {
    [[NSColor separatorColor] setFill];
    NSRectFill(NSMakeRect(self.bounds.size.width / 2 - 0.5, 0, 1, self.bounds.size.height));
}
- (void)mouseDown:(NSEvent *)e {
    [self mouseDragged:e];
}
- (void)mouseDragged:(NSEvent *)e {
    if (!self.onDrag) return;
    NSPoint pt = [self.superview convertPoint:e.locationInWindow fromView:nil];
    self.onDrag(pt.x);
}
@end

@interface PGMPassLabel : NSTextField
@end
@implementation PGMPassLabel
- (NSView *)hitTest:(NSPoint)point { return nil; }   // 标签不吃鼠标事件
@end

// 导出 ISO 的选项：标题 + 游戏图标（ICON0）+ 背景图（PIC1）
static NSColor *HLColor(NSString *nm, CGFloat dr, CGFloat dg, CGFloat db,
                        CGFloat lr, CGFloat lg, CGFloat lb) {
    if (@available(macOS 10.15, *)) {
        return [NSColor colorWithName:nm dynamicProvider:^NSColor *(NSAppearance *a) {
            NSAppearanceName m = [a bestMatchFromAppearancesWithNames:
                @[NSAppearanceNameDarkAqua, NSAppearanceNameAqua]];
            BOOL dark = [m isEqualToString:NSAppearanceNameDarkAqua];
            return [NSColor colorWithSRGBRed:(dark ? dr : lr) green:(dark ? dg : lg)
                                        blue:(dark ? db : lb) alpha:1.0];
        }];
    }
    return [NSColor colorWithSRGBRed:dr green:dg blue:db alpha:1.0];
}

static NSSet<NSString *> *HLLuaKeywords(void) {
    static NSSet *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [NSSet setWithArray:@[@"and",@"break",@"do",@"else",@"elseif",@"end",
            @"false",@"for",@"function",@"if",@"in",@"local",@"nil",@"not",
            @"or",@"repeat",@"return",@"then",@"true",@"until",@"while"]];
    });
    return s;
}

static NSSet<NSString *> *HLInstrs(void) {
    static NSSet *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [NSSet setWithArray:@[
            @"allclear",@"textclear",@"textcl",@"textrecode",@"name",@"say",@"text",
            @"bg",@"fg",@"fgcl",@"bgmov",@"bgon",@"bgeff",@"bgxy",
            @"fgmov",@"fgon",@"fgeff",@"fgxy",
            @"bgm",@"bgmstop",@"bgmfade",@"sound",@"soundstop",@"voice",@"voicestop",
            @"voicereplay",@"playfile",@"video",@"pmplay",
            @"wait",@"pause",@"waittime",@"quake",@"monocro",
            @"jump",@"goto",@"gotoif",@"drawtitle",@"drawramus",@"drawload",
            @"drawconfig",@"drawcg",@"quit",
            @"msgboxon",@"msgboxoff",
            @"animation",@"animationcl",@"ani",@"aniset",@"anion",@"anioff",@"anixy",
            @"font",@"fontcolor",@"fontwidth",@"textlen",@"textline",@"fadetimereset",
            @"speakmode",@"value",
            @"mp3load",@"mp3play",@"mp3stop",@"mp3pause",@"mp3resume",@"mp3unload",
            @"mp3replay",@"mp3playtimes",
            @"wavload",@"wavplay",@"wavstop",@"wavpause",@"wavresume",@"wavunload",
            @"wavvolume",@"wavplaytimes",
            @"SET_TITLE_BUTTON",@"SET_TITLE_COORD",@"SET_TITLE_ICON",
        ]];
    });
    return s;
}

static BOOL HLNameChar(unichar c) {
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
           (c >= '0' && c <= '9') || c == '_';
}

static void HLApply(NSTextView *tv) {
    NSTextStorage *ts = tv.textStorage;
    NSString *s = tv.string;
    NSUInteger n = s.length;
    NSDictionary *base = @{NSFontAttributeName:
        [NSFont monospacedSystemFontOfSize:13 weight:NSFontWeightRegular],
        NSForegroundColorAttributeName: NSColor.textColor};
    NSColor *cComment = HLColor(@"hlc", 0.45,0.63,0.45, 0.33,0.55,0.33);
    NSColor *cString  = HLColor(@"hls", 0.93,0.55,0.44, 0.70,0.25,0.18);
    NSColor *cKeyword = HLColor(@"hlk", 0.90,0.48,0.80, 0.58,0.20,0.58);
    NSColor *cInstr   = HLColor(@"hli", 0.48,0.71,0.95, 0.10,0.35,0.70);
    NSColor *cNumber  = HLColor(@"hln", 0.92,0.72,0.42, 0.62,0.42,0.06);
    NSColor *cLabel   = HLColor(@"hll", 0.95,0.79,0.45, 0.72,0.52,0.02);

    [ts beginEditing];
    [ts setAttributes:base range:NSMakeRange(0, n)];
    NSUInteger i = 0;
    while (i < n) {
        unichar c = [s characterAtIndex:i];
        if (c == '-' && i + 1 < n && [s characterAtIndex:i + 1] == '-') {
            NSUInteger e = i;
            while (e < n && [s characterAtIndex:e] != '\n') e++;
            [ts addAttribute:NSForegroundColorAttributeName value:cComment
                       range:NSMakeRange(i, e - i)];
            i = e;
            continue;
        }
        if (c == '"' || c == '\'') {
            unichar q = c;
            NSUInteger e = i + 1;
            while (e < n) {
                unichar ch = [s characterAtIndex:e];
                if (ch == '\\') { e += 2; continue; }
                if (ch == q) { e++; break; }
                e++;
            }
            [ts addAttribute:NSForegroundColorAttributeName value:cString
                       range:NSMakeRange(i, e - i)];
            i = e;
            continue;
        }
        if (c >= '0' && c <= '9') {
            NSUInteger e = i;
            while (e < n) {
                unichar ch = [s characterAtIndex:e];
                if (!((ch >= '0' && ch <= '9') || ch == '.' || ch == 'x' || ch == 'X'))
                    break;
                e++;
            }
            [ts addAttribute:NSForegroundColorAttributeName value:cNumber
                       range:NSMakeRange(i, e - i)];
            i = e;
            continue;
        }
        if (c == '*') {
            if (i == 0 || !HLNameChar([s characterAtIndex:i - 1])) {
                NSUInteger e = i + 1;
                while (e < n && HLNameChar([s characterAtIndex:e])) e++;
                if (e > i + 1) {
                    [ts addAttribute:NSForegroundColorAttributeName value:cLabel
                               range:NSMakeRange(i, e - i)];
                    i = e;
                    continue;
                }
            }
            i++;
            continue;
        }
        if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_') {
            NSUInteger e = i + 1;
            while (e < n && HLNameChar([s characterAtIndex:e])) e++;
            NSString *w = [s substringWithRange:NSMakeRange(i, e - i)];
            NSColor *col = [HLLuaKeywords() containsObject:w] ? cKeyword
                         : ([HLInstrs() containsObject:w] ? cInstr : nil);
            if (col)
                [ts addAttribute:NSForegroundColorAttributeName value:col
                           range:NSMakeRange(i, e - i)];
            i = e;
            continue;
        }
        i++;
    }
    [ts endEditing];
    tv.typingAttributes = base;
}

@interface ISOOptions : NSObject
@property (strong) NSView *view;
@property (strong) NSTextField *titleField;
@property (strong) NSTextField *iconLabel;
@property (strong) NSTextField *bgLabel;
@property (copy) NSString *iconPath;
@property (copy) NSString *bgPath;
@end

@implementation ISOOptions
- (instancetype)initWithTitle:(NSString *)title {
    if ((self = [super init])) {
        NSView *v = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 380, 100)];

        NSTextField *tLbl = [NSTextField labelWithString:@"标题"];
        tLbl.frame = NSMakeRect(0, 76, 40, 18);
        tLbl.font = [NSFont systemFontOfSize:12];
        [v addSubview:tLbl];

        _titleField = [[NSTextField alloc] initWithFrame:NSMakeRect(44, 72, 336, 24)];
        _titleField.stringValue = title ?: @"";
        [v addSubview:_titleField];

        NSButton *iconBtn = [NSButton buttonWithTitle:@"选图标…" target:self action:@selector(chooseIcon:)];
        iconBtn.frame = NSMakeRect(0, 42, 92, 24);
        [v addSubview:iconBtn];
        _iconLabel = [PGMPassLabel labelWithString:@"未选（144×80，用模板默认图）"];
        _iconLabel.frame = NSMakeRect(100, 45, 280, 18);
        _iconLabel.font = [NSFont systemFontOfSize:11];
        _iconLabel.textColor = NSColor.secondaryLabelColor;
        _iconLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
        [v addSubview:_iconLabel];

        NSButton *bgBtn = [NSButton buttonWithTitle:@"选背景…" target:self action:@selector(chooseBG:)];
        bgBtn.frame = NSMakeRect(0, 8, 92, 24);
        [v addSubview:bgBtn];
        _bgLabel = [PGMPassLabel labelWithString:@"未选（480×272，不加背景图）"];
        _bgLabel.frame = NSMakeRect(100, 11, 280, 18);
        _bgLabel.font = [NSFont systemFontOfSize:11];
        _bgLabel.textColor = NSColor.secondaryLabelColor;
        _bgLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
        [v addSubview:_bgLabel];

        self.view = v;
    }
    return self;
}

- (void)pickInto:(void (^)(NSString *path))done {
    NSOpenPanel *op = [NSOpenPanel openPanel];
    op.canChooseFiles = YES;
    op.canChooseDirectories = NO;
    restrictToImages(op);
    if ([op runModal] != NSModalResponseOK || !op.URL) return;
    done(op.URL.path);
}

- (void)chooseIcon:(id)sender {
    [self pickInto:^(NSString *p) {
        self.iconPath = p;
        self.iconLabel.stringValue = p.lastPathComponent;
        self.iconLabel.textColor = NSColor.labelColor;
    }];
}

- (void)chooseBG:(id)sender {
    [self pickInto:^(NSString *p) {
        self.bgPath = p;
        self.bgLabel.stringValue = p.lastPathComponent;
        self.bgLabel.textColor = NSColor.labelColor;
    }];
}
@end



@interface StudioController : NSObject <NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSTextViewDelegate, NSTextFieldDelegate>
@property (strong) NSWindow *window;
@property (strong) NSTableView *catTable;
@property (strong) NSScrollView *gridScroll;
@property (strong) PGMFlippedView *gridDoc;
@property (assign) NSInteger selItem;
@property (strong) NSTextField *status;
@property (strong) NSTextField *pathLabel;
@property (strong) NSArray<NSString *> *categories;
@property (strong) NSMutableDictionary<NSString *, NSArray<AssetItem *> *> *assets;
@property (copy) NSString *projectRoot;
@property (assign) NSInteger selCat;
// —— 剧本编辑 ——
@property (strong) NSView *assetView;
@property (strong) NSView *scriptView;
@property (strong) NSSegmentedControl *tabs;
@property (strong) NSTableView *fileTable;
@property (strong) NSTextView *editor;
@property (strong) NSArray<NSString *> *scriptFiles;
@property (copy) NSString *curScript;
@property (assign) BOOL dirty;
@property (strong) NSButton *runBtn;
@property (strong) NSButton *saveBtn;
@property (strong) AVAudioPlayer *player;
// —— 布局编辑 ——
@property (strong) NSView *layoutView;
@property (strong) NSMutableDictionary<NSString *, NSNumber *> *layoutValues;
@property (strong) NSMutableDictionary<NSString *, NSTextField *> *layoutReadouts;
@property (strong) NSMutableDictionary<NSString *, NSSlider *> *layoutSliders;
@property (strong) id previewView;
@property (assign) BOOL layoutDirty;
@property (copy) NSString *playingPath;
@property (assign) NSInteger previewOptionCount;
@property (strong) NSTextField *fitWarning;
@property (assign) BOOL showHandInGame;
@property (strong) NSTextField *previewOffsetLabel;
@property (strong) NSButton *titleChk;
@property (strong) NSArray *layoutSections;
@property (assign) NSInteger shotTab;
@property (copy) NSString *shotPath;
@property (assign) NSInteger curSection;
@property (strong) NSSearchField *gridSearch;
@property (strong) NSSlider *gridZoom;
@property (strong) NSTextField *gridCount;
@property (strong) NSArray<NSDictionary *> *swapSpecs;
@property (strong) NSScrollView *layoutPanel;
@property (strong) PGMDivider *layoutDivider;
@property (assign) CGFloat layoutPanelWidth;
@property (strong) NSView *layoutDoc;
@property (strong) NSMutableArray *layoutRows;
@end

@implementation StudioController

- (instancetype)init {
    if ((self = [super init])) {
        _categories = @[];
        _assets = [NSMutableDictionary dictionary];
        _scriptFiles = @[];
        _selCat = -1;
    }
    return self;
}

#pragma mark - 扫描工程

static BOOL isImage(NSString *p) {
    NSString *e = p.pathExtension.lowercaseString;
    return [e isEqualToString:@"png"] || [e isEqualToString:@"jpg"] || [e isEqualToString:@"jpeg"];
}
static BOOL isAudio(NSString *p) {
    NSString *e = p.pathExtension.lowercaseString;
    return [e isEqualToString:@"mp3"] || [e isEqualToString:@"wav"] || [e isEqualToString:@"ogg"];
}

/* 新建工程时写的示例剧本：只播一句台词就结束，别跳回自己造成死循环 */
static NSString *PGMSampleMainScript(void) {
    return @"-- 你的剧本写在这里\n"
        @"-- 一句台词两行：text(...) 然后 textcl()\n\n"
        @"*start\n"
        @"msgboxon()\n\n"
        @"text(\"第一句台词。\")\n"
        @"textcl()\n\n"
        @"-- 剧本到此结束，从这里继续往下写\n";
}

- (NSImage *)thumbOf:(NSString *)path {
    NSURL *url = [NSURL fileURLWithPath:path];
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    if (!src) return nil;
    NSDictionary *opts = @{ (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
                            (id)kCGImageSourceThumbnailMaxPixelSize: @(kThumbW * 2),
                            (id)kCGImageSourceCreateThumbnailWithTransform: @YES };
    CGImageRef cg = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)opts);
    CFRelease(src);
    if (!cg) return nil;
    NSImage *img = [[NSImage alloc] initWithCGImage:cg size:NSMakeSize(kThumbW, kThumbH)];
    CGImageRelease(cg);
    return img;
}

- (NSString *)commandFor:(NSString *)file category:(NSString *)cat {
    NSString *base = file;
    NSString *stem = file.stringByDeletingPathExtension;
    if ([cat isEqualToString:@"bg"] || [cat isEqualToString:@"bgimage"])
        return [NSString stringWithFormat:@"bg(\"%@\")", base];
    if ([cat isEqualToString:@"fg"] || [cat isEqualToString:@"fgimage"])
        return [NSString stringWithFormat:@"fg(\"%@\")", base];
    if ([cat isEqualToString:@"音乐"])
        return [NSString stringWithFormat:@"bgm(\"%@\")", base];
    if ([cat isEqualToString:@"音效"])
        return [NSString stringWithFormat:@"sound(\"%@\")", base];
    if ([cat isEqualToString:@"语音"])
        return [NSString stringWithFormat:@"voice(\"%@\")", base];
    if (isImage(base))
        return [NSString stringWithFormat:@"fg(\"%@\")", base];
    return [NSString stringWithFormat:@"-- %@", stem];
}

- (void)updateTitle {
    self.window.title = self.projectRoot
        ? [NSString stringWithFormat:@"PGM Studio — %@", self.projectRoot.lastPathComponent]
        : @"PGM Studio";
    self.window.documentEdited = (self.dirty || self.layoutDirty);
}

- (void)loadProject:(NSString *)root {
    if (self.projectRoot && ![root isEqualToString:self.projectRoot] &&
        ![self confirmDiscardIfNeeded:@"打开另一个工程"]) return;

    self.projectRoot = root;
    self.pathLabel.stringValue = root;
    self.selItem = -1;
    self.selCat = -1;
    self.curScript = nil;
    self.editor.string = @"";
    self.dirty = NO;
    self.saveBtn.enabled = NO;
    [self updateTitle];
    [NSUserDefaults.standardUserDefaults setObject:root forKey:@"lastProject"];
    {
        NSMutableArray *rec = [[NSUserDefaults.standardUserDefaults
            arrayForKey:@"recentProjects"] mutableCopy] ?: [NSMutableArray array];
        [rec removeObject:root];
        [rec insertObject:root atIndex:0];
        while (rec.count > 8) [rec removeLastObject];
        [NSUserDefaults.standardUserDefaults setObject:rec forKey:@"recentProjects"];
    }
    [self reloadAssetList];
    self.runBtn.enabled = (root.length > 0);
    [self loadScriptList];
    BOOL hasTitle = [self titleSceneEnabled];
    self.titleChk.state = hasTitle ? NSControlStateValueOn : NSControlStateValueOff;

    [self.previewView setValue:@(hasTitle) forKey:@"showTitle"];
    [self loadLayoutConfig];
    [self loadPreviewImages];
    [self loadGameFont];
    NSInteger off = [NSUserDefaults.standardUserDefaults integerForKey:@"previewTextOffset"];
    [self.previewView setValue:@(off) forKey:@"textOffset"];
    if (self.previewOffsetLabel)
        self.previewOffsetLabel.stringValue = [NSString stringWithFormat:@"%ld", (long)off];
}

/* 只重新扫描素材，不动当前分类、剧本和编辑器内容。
   导入文件、删除文件后用它刷新，避免把用户正在编辑的剧本冲掉。 */
- (void)reloadAssetList {
    NSString *root = self.projectRoot;
    NSString *keepCat = (self.selCat >= 0 && self.selCat < (NSInteger)self.categories.count)
                        ? self.categories[self.selCat] : nil;
    [self.assets removeAllObjects];
    NSFileManager *fm = NSFileManager.defaultManager;

    // 图片：src/files/<类型>/...  也兼容解包出来的 bgimage / fgimage
    NSArray *imgRoots = @[ [root stringByAppendingPathComponent:@"src/files"],
                           [root stringByAppendingPathComponent:@"bgimage"],
                           [root stringByAppendingPathComponent:@"fgimage"],
                           [root stringByAppendingPathComponent:@"image"] ];
    for (NSString *r in imgRoots) {
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:r isDirectory:&isDir] || !isDir) continue;
        NSArray *subs = [fm contentsOfDirectoryAtPath:r error:NULL];
        // 目录里直接放着图片（解包出来的 bgimage/ 就是这种）
        {
            NSMutableArray *flat = [NSMutableArray array];
            for (NSString *f in subs) {
                if (!isImage(f)) continue;
                NSString *fp = [r stringByAppendingPathComponent:f];
                AssetItem *it = [AssetItem new];
                it.name = f; it.path = fp;
                it.command = [self commandFor:f category:r.lastPathComponent];
                it.thumb = [self thumbOf:fp];
                [flat addObject:it];
            }
            if (flat.count) {
                [flat sortUsingComparator:^NSComparisonResult(AssetItem *a, AssetItem *b){
                    return [a.name compare:b.name options:NSNumericSearch];
                }];
                self.assets[r.lastPathComponent] = flat;
            }
        }
        for (NSString *sub in subs) {
            if ([sub hasPrefix:@"."]) continue;
            NSString *sp = [r stringByAppendingPathComponent:sub];
            BOOL subIsDir = NO;
            [fm fileExistsAtPath:sp isDirectory:&subIsDir];
            if (!subIsDir) continue;
            NSMutableArray *items = [NSMutableArray array];
            for (NSString *f in [fm contentsOfDirectoryAtPath:sp error:NULL]) {
                if (!isImage(f)) continue;
                NSString *fp = [sp stringByAppendingPathComponent:f];
                AssetItem *it = [AssetItem new];
                it.name = f; it.path = fp;
                it.command = [self commandFor:f category:sub];
                it.thumb = [self thumbOf:fp];
                [items addObject:it];
            }
            if (items.count) {
                [items sortUsingComparator:^NSComparisonResult(AssetItem *a, AssetItem *b){
                    return [a.name compare:b.name options:NSNumericSearch];
                }];
                NSMutableArray *merged = [NSMutableArray arrayWithArray:self.assets[sub] ?: @[]];
                [merged addObjectsFromArray:items];
                self.assets[sub] = merged;
            }
        }
    }
    // 音频
    NSArray *audioDirs = @[ @[@"音乐", @"bgm"], @[@"音效", @"sound"], @[@"语音", @"voice"] ];
    for (NSArray *pair in audioDirs) {
        NSString *d = [[root stringByAppendingPathComponent:@"bin/data"]
                        stringByAppendingPathComponent:pair[1]];
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:d isDirectory:&isDir] || !isDir) continue;
        NSMutableArray *items = [NSMutableArray array];
        for (NSString *f in [fm contentsOfDirectoryAtPath:d error:NULL]) {
            if (!isAudio(f)) continue;
            AssetItem *it = [AssetItem new];
            it.name = f;
            it.path = [d stringByAppendingPathComponent:f];
            it.command = [self commandFor:f category:pair[0]];
            [items addObject:it];
        }
        if (items.count) {
            [items sortUsingComparator:^NSComparisonResult(AssetItem *a, AssetItem *b){
                return [a.name compare:b.name options:NSNumericSearch];
            }];
            self.assets[pair[0]] = items;
        }
    }

    NSMutableArray *cats = [NSMutableArray array];
    for (NSString *k in @[@"bg", @"fg", @"title", @"gallery", @"rule", @"system", @"音乐", @"音效", @"语音"]) {
        if (!self.assets[k]) self.assets[k] = @[];      // 空的也列出来，显示 0
        if (![cats containsObject:k]) [cats addObject:k];
    }
    for (NSString *k in self.assets.allKeys)
        if (![cats containsObject:k]) [cats addObject:k];
    self.categories = cats;
    NSInteger keep = keepCat ? [cats indexOfObject:keepCat] : NSNotFound;
    self.selCat = (keep != NSNotFound) ? keep : (cats.count ? 0 : -1);
    [self.catTable reloadData];
    if (self.selCat >= 0)
        [self.catTable selectRowIndexes:[NSIndexSet indexSetWithIndex:self.selCat]
                   byExtendingSelection:NO];
    [self rebuildGrid];
    NSInteger n = 0;
    for (NSString *k in cats) n += self.assets[k].count;
    self.status.stringValue = [NSString stringWithFormat:@"共 %ld 个素材，点一下即复制指令", (long)n];
    for (NSString *k in cats)
        fprintf(stdout, "  %-10s %3lu\n", k.UTF8String, (unsigned long)self.assets[k].count);
    fprintf(stdout, "  合计 %ld\n", (long)n);
    fflush(stdout);
}

#pragma mark - 界面

- (void)buildUI {
    NSRect frame = NSMakeRect(0, 0, 1100, 700);
    self.window = [[NSWindow alloc] initWithContentRect:frame
        styleMask:(NSWindowStyleMaskTitled|NSWindowStyleMaskClosable|NSWindowStyleMaskResizable)
          backing:NSBackingStoreBuffered defer:NO];
    self.window.title = @"PGM Studio";
    self.window.delegate = self;
    NSView *cv = self.window.contentView;
    CGFloat W = frame.size.width, H = frame.size.height;

    // 顶部：页签切换
    self.tabs = [[NSSegmentedControl alloc] initWithFrame:NSMakeRect(16, H - 44, 280, 28)];
    self.tabs.segmentCount = 3;
    [self.tabs setLabel:@"素材" forSegment:0];
    [self.tabs setLabel:@"剧本" forSegment:1];
    [self.tabs setLabel:@"布局" forSegment:2];
    self.tabs.selectedSegment = 0;
    self.tabs.target = self;
    self.tabs.action = @selector(switchTab:);
    self.tabs.autoresizingMask = NSViewMinYMargin;
    [cv addSubview:self.tabs];

    NSButton *recentBtn = [NSButton buttonWithTitle:@"最近…" target:self action:@selector(showRecent:)];
    recentBtn.frame = NSMakeRect(W - 576, H - 46, 78, 30);
    recentBtn.autoresizingMask = NSViewMinYMargin|NSViewMinXMargin;
    [cv addSubview:recentBtn];

    NSButton *isoBtn = [NSButton buttonWithTitle:@"导出 ISO…" target:self action:@selector(exportISO:)];
    isoBtn.frame = NSMakeRect(W - 490, H - 46, 112, 30);
    isoBtn.autoresizingMask = NSViewMinYMargin|NSViewMinXMargin;
    [cv addSubview:isoBtn];

    NSButton *expBtn = [NSButton buttonWithTitle:@"导出游戏…" target:self action:@selector(exportGame:)];
    expBtn.frame = NSMakeRect(W - 370, H - 46, 114, 30);
    expBtn.autoresizingMask = NSViewMinYMargin|NSViewMinXMargin;
    [cv addSubview:expBtn];

    NSButton *newBtn = [NSButton buttonWithTitle:@"新建工程…" target:self action:@selector(newProject:)];
    newBtn.frame = NSMakeRect(W - 246, H - 46, 110, 30);
    newBtn.autoresizingMask = NSViewMinYMargin|NSViewMinXMargin;
    [cv addSubview:newBtn];

    NSButton *openBtn = [NSButton buttonWithTitle:@"打开工程…" target:self action:@selector(openProject:)];
    openBtn.frame = NSMakeRect(W - 126, H - 46, 110, 30);
    openBtn.autoresizingMask = NSViewMinYMargin|NSViewMinXMargin;
    [cv addSubview:openBtn];

    self.pathLabel = [[PGMPassLabel alloc] initWithFrame:NSMakeRect(16, H - 68, W - 380, 16)];
    self.pathLabel.stringValue = @"（未打开工程）";
    self.pathLabel.editable = NO;
    self.pathLabel.selectable = NO;
    self.pathLabel.bezeled = NO;
    self.pathLabel.drawsBackground = NO;
    self.pathLabel.autoresizingMask = NSViewWidthSizable|NSViewMinYMargin;
    self.pathLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
    self.pathLabel.textColor = NSColor.secondaryLabelColor;
    self.pathLabel.font = [NSFont systemFontOfSize:11];
    [cv addSubview:self.pathLabel];

    NSRect body = NSMakeRect(0, 26, W, H - 94);

    /* ---------------- 素材页 ---------------- */
    self.assetView = [[NSView alloc] initWithFrame:body];
    self.assetView.autoresizingMask = NSViewWidthSizable|NSViewHeightSizable;
    [cv addSubview:self.assetView];
    CGFloat aw = body.size.width, ah = body.size.height;

    NSScrollView *lsv = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 170, ah)];
    lsv.autoresizingMask = NSViewHeightSizable;
    lsv.hasVerticalScroller = YES;
    lsv.drawsBackground = NO;
    self.catTable = [[NSTableView alloc] initWithFrame:lsv.bounds];
    NSTableColumn *col = [[NSTableColumn alloc] initWithIdentifier:@"c"];
    col.width = 160;
    [self.catTable addTableColumn:col];
    self.catTable.headerView = nil;
    self.catTable.dataSource = self;
    self.catTable.delegate = self;
    self.catTable.rowHeight = 26;
    lsv.documentView = self.catTable;
    [self.assetView addSubview:lsv];

    self.gridSearch = [[NSSearchField alloc] initWithFrame:NSMakeRect(178, ah - 30, 220, 24)];
    self.gridSearch.placeholderString = @"搜索当前分类";
    self.gridSearch.target = self;
    self.gridSearch.action = @selector(searchChanged:);
    self.gridSearch.autoresizingMask = NSViewMinYMargin;
    [self.assetView addSubview:self.gridSearch];

    self.gridCount = [NSTextField labelWithString:@""];
    self.gridCount.frame = NSMakeRect(404, ah - 27, 150, 18);
    self.gridCount.font = [NSFont systemFontOfSize:11];
    self.gridCount.textColor = NSColor.secondaryLabelColor;
    self.gridCount.autoresizingMask = NSViewMinYMargin;
    [self.assetView addSubview:self.gridCount];

    self.gridZoom = [[NSSlider alloc] initWithFrame:NSMakeRect(aw - 208, ah - 30, 128, 24)];
    self.gridZoom.minValue = 88;
    self.gridZoom.maxValue = 220;
    self.gridZoom.doubleValue = 132;
    self.gridZoom.continuous = NO;
    self.gridZoom.target = self;
    self.gridZoom.action = @selector(zoomChanged:);
    self.gridZoom.autoresizingMask = NSViewMinYMargin|NSViewMinXMargin;
    [self.assetView addSubview:self.gridZoom];

    NSTextField *zoomLbl = [NSTextField labelWithString:@"缩略图"];
    zoomLbl.frame = NSMakeRect(aw - 264, ah - 27, 50, 18);
    zoomLbl.font = [NSFont systemFontOfSize:11];
    zoomLbl.textColor = NSColor.secondaryLabelColor;
    zoomLbl.autoresizingMask = NSViewMinYMargin|NSViewMinXMargin;
    [self.assetView addSubview:zoomLbl];

    self.gridScroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(170, 0, aw - 170, ah - 36)];
    self.gridScroll.hasVerticalScroller = YES;
    self.gridScroll.drawsBackground = NO;
    self.gridScroll.autoresizingMask = NSViewWidthSizable|NSViewHeightSizable;
    self.gridDoc = [[PGMFlippedView alloc] initWithFrame:NSMakeRect(0, 0, aw - 170, ah - 36)];
    self.gridScroll.documentView = self.gridDoc;
    [self.assetView addSubview:self.gridScroll];

    __weak typeof(self) weakSelf = self;
    self.gridDoc.onFileDrop = ^(NSArray<NSURL *> *urls) {
        [weakSelf importFiles:urls];
    };

    /* ---------------- 剧本页 ---------------- */
    self.scriptView = [[NSView alloc] initWithFrame:body];
    self.scriptView.autoresizingMask = NSViewWidthSizable|NSViewHeightSizable;
    self.scriptView.hidden = YES;
    [cv addSubview:self.scriptView];

    self.titleChk = [NSButton checkboxWithTitle:@"启动时显示标题画面"
                                          target:self action:@selector(toggleTitle:)];
    self.titleChk.frame = NSMakeRect(8, ah - 26, 190, 22);
    self.titleChk.autoresizingMask = NSViewMinYMargin;
    [self.scriptView addSubview:self.titleChk];

    NSScrollView *fsv = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 200, ah - 30)];
    fsv.autoresizingMask = NSViewHeightSizable;
    fsv.hasVerticalScroller = YES;
    fsv.drawsBackground = NO;
    self.fileTable = [[NSTableView alloc] initWithFrame:fsv.bounds];
    NSTableColumn *fc = [[NSTableColumn alloc] initWithIdentifier:@"f"];
    fc.width = 190;
    [self.fileTable addTableColumn:fc];
    self.fileTable.headerView = nil;
    self.fileTable.dataSource = self;
    self.fileTable.delegate = self;
    self.fileTable.rowHeight = 24;
    fsv.documentView = self.fileTable;
    [self.scriptView addSubview:fsv];

    NSScrollView *esv = [[NSScrollView alloc] initWithFrame:NSMakeRect(200, 0, aw - 200, ah)];
    esv.autoresizingMask = NSViewWidthSizable|NSViewHeightSizable;
    esv.hasVerticalScroller = YES;
    esv.hasHorizontalScroller = YES;
    esv.borderType = NSNoBorder;
    self.editor = [[NSTextView alloc] initWithFrame:esv.bounds];
    self.editor.minSize = NSMakeSize(0, 0);
    self.editor.maxSize = NSMakeSize(FLT_MAX, FLT_MAX);
    self.editor.verticallyResizable = YES;
    self.editor.horizontallyResizable = YES;
    self.editor.autoresizingMask = NSViewWidthSizable;
    self.editor.textContainer.widthTracksTextView = NO;
    self.editor.textContainer.containerSize = NSMakeSize(FLT_MAX, FLT_MAX);
    self.editor.font = [NSFont monospacedSystemFontOfSize:13 weight:NSFontWeightRegular];
    self.editor.richText = NO;
    self.editor.allowsUndo = YES;
    self.editor.automaticQuoteSubstitutionEnabled = NO;
    self.editor.automaticDashSubstitutionEnabled = NO;
    self.editor.textColor = NSColor.textColor;
    self.editor.backgroundColor = NSColor.textBackgroundColor;
    self.editor.delegate = self;
    esv.documentView = self.editor;
    [self.scriptView addSubview:esv];

    /* ---------------- 底部 ---------------- */
    self.status = [NSTextField labelWithString:@"打开一个工程开始"];
    self.status.frame = NSMakeRect(16, 5, W - 300, 18);
    self.status.autoresizingMask = NSViewWidthSizable|NSViewMaxYMargin;
    self.status.font = [NSFont systemFontOfSize:12];
    self.status.textColor = NSColor.secondaryLabelColor;
    [cv addSubview:self.status];

    self.saveBtn = [NSButton buttonWithTitle:@"保存" target:self action:@selector(saveScript:)];
    self.saveBtn.frame = NSMakeRect(W - 200, 2, 84, 26);
    self.saveBtn.autoresizingMask = NSViewMinXMargin|NSViewMaxYMargin;
    self.saveBtn.keyEquivalent = @"s";
    self.saveBtn.keyEquivalentModifierMask = NSEventModifierFlagCommand;
    self.saveBtn.enabled = NO;
    [cv addSubview:self.saveBtn];

    self.runBtn = [NSButton buttonWithTitle:@"运行 ▶" target:self action:@selector(runGame:)];
    self.runBtn.frame = NSMakeRect(W - 110, 2, 94, 26);
    self.runBtn.autoresizingMask = NSViewMinXMargin|NSViewMaxYMargin;
    self.runBtn.bezelStyle = NSBezelStyleRounded;
    self.runBtn.enabled = NO;
    [cv addSubview:self.runBtn];

    [self buildLayoutTabIn:cv body:body];

    [self.window center];
    [self.window makeKeyAndOrderFront:nil];

    dispatch_async(dispatch_get_main_queue(), ^{ [self rebuildGrid]; });
}

- (void)switchTab:(id)sender {
    NSInteger t = self.tabs.selectedSegment;
    self.assetView.hidden  = (t != 0);
    self.scriptView.hidden = (t != 1);
    self.layoutView.hidden = (t != 2);
}

/* ---------- 剧本文件 ---------- */

/* 切文件/工程前确认未保存的改动。返回 NO 表示用户点了取消。 */
- (BOOL)confirmDiscardIfNeeded:(NSString *)what {
    if (!self.dirty && !self.layoutDirty) return YES;
    NSAlert *a = [NSAlert new];
    a.messageText = @"有未保存的改动";
    a.informativeText = [NSString stringWithFormat:@"%@ 会丢掉这些改动。", what];
    [a addButtonWithTitle:@"保存并继续"];
    [a addButtonWithTitle:@"不保存"];
    [a addButtonWithTitle:@"取消"];
    a.alertStyle = NSAlertStyleWarning;
    NSModalResponse r = [a runModal];
    if (r == NSAlertFirstButtonReturn) {
        [self saveScript:nil];
        return !(self.dirty || self.layoutDirty);
    }
    return r == NSAlertSecondButtonReturn;
}

- (void)loadScriptList {
    NSMutableArray *out = [NSMutableArray array];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray *dirs = @[ @"src/user", @"src", @"scenario" ];
    for (NSString *d in dirs) {
        NSString *p = [self.projectRoot stringByAppendingPathComponent:d];
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:p isDirectory:&isDir] || !isDir) continue;
        for (NSString *f in [fm contentsOfDirectoryAtPath:p error:NULL]) {
            NSString *e = f.pathExtension.lowercaseString;
            if ([e isEqualToString:@"ev"] || [e isEqualToString:@"ks"] || [e isEqualToString:@"lua"])
                [out addObject:[p stringByAppendingPathComponent:f]];
        }
    }
    [out sortUsingSelector:@selector(compare:)];
    self.scriptFiles = out;
    fprintf(stdout, "  剧本文件 %lu 个\n", (unsigned long)out.count);
    for (NSString *f in out) fprintf(stdout, "    %s\n", f.lastPathComponent.UTF8String);
    fflush(stdout);
    [self.fileTable reloadData];
    if (!out.count) {
        self.curScript = nil;
        return;
    }
    // 尽量留在当前文件；不要每次刷新都把用户切回第一个文件
    NSInteger row = self.curScript ? [out indexOfObject:self.curScript] : NSNotFound;
    if (row == NSNotFound) row = 0;
    [self.fileTable selectRowIndexes:[NSIndexSet indexSetWithIndex:row]
                byExtendingSelection:NO];
    [self openScript:out[row]];
}

- (NSString *)readText:(NSString *)path {
    NSData *d = [NSData dataWithContentsOfFile:path];
    if (!d) return @"";
    NSString *s = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
    if (s) return s;
    // 老文件是 GBK/GB18030
    NSStringEncoding gb = CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingGB_18030_2000);
    s = [[NSString alloc] initWithData:d encoding:gb];
    if (s) return s;
    return [[NSString alloc] initWithData:d encoding:NSISOLatin1StringEncoding] ?: @"";
}

- (void)openScript:(NSString *)path {
    if ([path isEqualToString:self.curScript]) return;   // 同一个文件，别重读冲掉编辑
    if (![self confirmDiscardIfNeeded:
          [NSString stringWithFormat:@"切换到 %@", path.lastPathComponent]]) {
        NSInteger row = self.curScript ? [self.scriptFiles indexOfObject:self.curScript]
                                       : NSNotFound;
        if (row != NSNotFound)
            [self.fileTable selectRowIndexes:[NSIndexSet indexSetWithIndex:row]
                        byExtendingSelection:NO];
        [self.fileTable reloadData];
        return;
    }
    self.curScript = path;
    self.editor.string = [self readText:path];
    HLApply(self.editor);
    self.dirty = NO;
    [self updateTitle];
    self.saveBtn.enabled = NO;
    self.status.stringValue = [NSString stringWithFormat:@"%@  ·  可直接编辑，保存后重新运行",
                               path.lastPathComponent];
}

- (NSString *)titleScriptPath {
    return [self.projectRoot stringByAppendingPathComponent:@"src/user/title.ev"];
}

- (BOOL)titleSceneEnabled {
    NSString *am = [self.projectRoot stringByAppendingPathComponent:@"src/am_start.ev"];
    NSString *t = [self readText:am];
    return [t containsString:@"jump(\"title.ev\")"];
}

- (void)toggleTitle:(NSButton *)b {
    if (!self.projectRoot) return;
    NSString *am = [self.projectRoot stringByAppendingPathComponent:@"src/am_start.ev"];
    NSMutableString *t = [[self readText:am] mutableCopy];
    if (!t.length) { self.status.stringValue = @"找不到 am_start.ev"; return; }

    if (b.state == NSControlStateValueOn) {
        NSString *title = @"-- 标题画面\n"
            @"-- 想换背景就把图放进 src/files/bg/ 再改下面这行\n\n"
            @"*start\n"
            @"allclear()\n"
            @"textclear()\n\n"
            @"bg(\"title.png\")\n"
            @"bgm(\"theme.wav\")\n\n"
            @"SET_TITLE_BUTTON(\"title_start.png\",\"title_quit.png\")\n"
            @"SET_TITLE_COORD(TITLE_BUTTON_DX,TITLE_BUTTON_DY,TITLE_BUTTON_STEP_DX,TITLE_BUTTON_STEP_DY)\n"
            @"drawtitle(*newgame,*quit)\n\n"
            @"*newgame\n"
            @"bgmstop()\n"
            @"jump(\"main.ev\")\n\n"
            @"*quit\n"
            @"QUIT()\n";
        NSError *err = nil;
        if (![title writeToFile:[self titleScriptPath] atomically:YES
                       encoding:NSUTF8StringEncoding error:&err]) {
            self.status.stringValue = @"写标题脚本失败";
            return;
        }
        [t replaceOccurrencesOfString:@"jump(\"main.ev\")" withString:@"jump(\"title.ev\")"
                              options:0 range:NSMakeRange(0, t.length)];
        self.status.stringValue = @"已启用标题画面（背景 title.png，音乐 theme.wav）";
    } else {
        [t replaceOccurrencesOfString:@"jump(\"title.ev\")" withString:@"jump(\"main.ev\")"
                              options:0 range:NSMakeRange(0, t.length)];
        self.status.stringValue = @"已关闭标题画面，启动后直接进剧情";
    }
    [t writeToFile:am atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    [self loadScriptList];
}

- (void)saveScript:(id)sender {
    NSMutableArray *done = [NSMutableArray array];
    BOOL failed = NO;

    if (self.dirty && self.curScript) {
        NSError *err = nil;
        NSString *text = self.editor.string;
        if (![text writeToFile:self.curScript atomically:YES
                    encoding:NSUTF8StringEncoding error:&err]) {
            self.status.stringValue = [NSString stringWithFormat:@"保存失败：%@", err.localizedDescription];
            failed = YES;
        } else {
            self.dirty = NO;
            [done addObject:self.curScript.lastPathComponent];
        }
    }
    if (self.layoutDirty) {
        if ([self saveLayoutConfig]) [done addObject:@"布局"];
        else failed = YES;
    }

    self.saveBtn.enabled = (self.dirty || self.layoutDirty);
    [self updateTitle];
    if (!failed)
        self.status.stringValue = done.count
            ? [NSString stringWithFormat:@"已保存 %@", [done componentsJoinedByString:@"、"]]
            : @"没有需要保存的改动";
}

- (void)runGame:(id)sender {
    if (!self.projectRoot) return;
    NSString *exeDir = NSBundle.mainBundle.executablePath.stringByDeletingLastPathComponent;
    NSString *engine = [exeDir stringByAppendingPathComponent:@"pgm-mac"];
    if (![NSFileManager.defaultManager isExecutableFileAtPath:engine]) {
        self.status.stringValue = @"找不到 pgm-mac，请先编译引擎";
        return;
    }
    NSTask *t = [NSTask new];
    t.executableURL = [NSURL fileURLWithPath:engine];
    t.arguments = @[ self.projectRoot ];
    t.currentDirectoryURL = [NSURL fileURLWithPath:exeDir];
    NSError *err = nil;
    if (![t launchAndReturnError:&err]) {
        self.status.stringValue = [NSString stringWithFormat:@"启动失败：%@", err.localizedDescription];
        return;
    }
    self.status.stringValue = @"已启动游戏窗口";
}

- (void)windowDidResize:(NSNotification *)n {
    [self rebuildGrid];
    [self layoutPanes];
}

- (NSString *)templateRoot {
    // 优先用打进 App 的工程当模板；从源码跑就用当前工程
    NSString *res = NSBundle.mainBundle.resourcePath;
    if (res) {
        NSString *g = [res stringByAppendingPathComponent:@"game"];
        BOOL isDir = NO;
        if ([NSFileManager.defaultManager fileExistsAtPath:g isDirectory:&isDir] && isDir)
            return g;
    }
    return self.projectRoot;
}

- (void)newProject:(id)sender {
    NSString *tpl = [self templateRoot];
    if (!tpl) {
        self.status.stringValue = @"找不到工程模板";
        return;
    }

    NSAlert *a = [NSAlert new];
    a.messageText = @"新建工程";
    a.informativeText = @"给新游戏起个名字（建议用英文或数字）：";
    [a addButtonWithTitle:@"下一步"];
    [a addButtonWithTitle:@"取消"];
    NSTextField *tf = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 260, 24)];
    tf.placeholderString = @"my-game";
    a.accessoryView = tf;
    if ([a runModal] != NSAlertFirstButtonReturn) return;

    NSString *name = tf.stringValue;
    if (!validLeafName(name)) {
        self.status.stringValue = @"工程名不能为空，也不能包含路径分隔符";
        return;
    }

    NSOpenPanel *op = [NSOpenPanel openPanel];
    op.canChooseDirectories = YES;
    op.canChooseFiles = NO;
    op.canCreateDirectories = YES;
    op.prompt = @"建在这里";
    op.message = @"选一个文件夹放新工程";
    if ([op runModal] != NSModalResponseOK || !op.URL) return;

    NSString *dest = [op.URL.path stringByAppendingPathComponent:name];
    NSFileManager *fm = NSFileManager.defaultManager;
    if ([fm fileExistsAtPath:dest]) {
        self.status.stringValue = [NSString stringWithFormat:@"%@ 已经存在", dest];
        return;
    }

    NSError *err = nil;
    [fm createDirectoryAtPath:dest withIntermediateDirectories:YES attributes:nil error:&err];
    for (NSString *sub in @[@"bin", @"src"]) {
        NSString *from = [tpl stringByAppendingPathComponent:sub];
        if (![fm fileExistsAtPath:from]) continue;
        if (![fm copyItemAtPath:from toPath:[dest stringByAppendingPathComponent:sub] error:&err]) {
            NSAlert *e = [NSAlert new];
            e.messageText = @"复制工程模板失败";
            e.informativeText = err.localizedDescription ?: @"未知错误";
            [e runModal];
            return;
        }
    }

    // 清掉模板里的存档和示例素材，新工程应该是干净的
    [fm removeItemAtPath:[dest stringByAppendingPathComponent:@"PGMSAVEDATA"] error:NULL];
    for (NSString *sub in @[@"src/files/bg", @"src/files/fg", @"src/files/gallery",
                            @"bin/data/bgm", @"bin/data/sound", @"bin/data/voice"]) {
        NSString *d = [dest stringByAppendingPathComponent:sub];
        for (NSString *f in [fm contentsOfDirectoryAtPath:d error:NULL]) {
            if ([f hasPrefix:@"."] || [f isEqualToString:@"README.txt"]) continue;
            if ([f.pathExtension.lowercaseString isEqualToString:@"lua"]) continue;  // CGlist.lua 保留
            if ([f isEqualToString:@"title.png"]) continue;  // 标题画面默认背景要留着
            [fm removeItemAtPath:[d stringByAppendingPathComponent:f] error:NULL];
        }
    }
    NSString *user = [dest stringByAppendingPathComponent:@"src/user"];
    [fm createDirectoryAtPath:user withIntermediateDirectories:YES attributes:nil error:NULL];
    NSString *emptyScript = PGMSampleMainScript();
    [emptyScript writeToFile:[user stringByAppendingPathComponent:@"main.ev"]
                  atomically:YES encoding:NSUTF8StringEncoding error:NULL];

    if (![fm fileExistsAtPath:[dest stringByAppendingPathComponent:@"src/user/main.ev"]]) {
        NSAlert *e = [NSAlert new];
        e.messageText = @"新建失败";
        e.informativeText = [NSString stringWithFormat:@"没能写入 %@", dest];
        [e runModal];
        return;
    }

    [self loadProject:dest];
    self.status.stringValue = [NSString stringWithFormat:@"已新建并打开 %@", name];

    NSAlert *ok = [NSAlert new];
    ok.messageText = [NSString stringWithFormat:@"已创建「%@」", name];
    ok.informativeText = [NSString stringWithFormat:
        @"位置：%@\n\n舞台素材是空的，把图片放进 src/files/bg 和 src/files/fg 再回素材页刷新。", dest];
    [ok runModal];
}

- (NSString *)exportScriptPath {
    NSString *res = NSBundle.mainBundle.resourcePath;
    if (res) {
        NSString *p = [res stringByAppendingPathComponent:@"export-app.sh"];
        if ([NSFileManager.defaultManager isExecutableFileAtPath:p]) return p;
    }
    // 从源码跑：二进制在 build/Release/ 下，往上两层是仓库根
    NSString *exeDir = NSBundle.mainBundle.executablePath.stringByDeletingLastPathComponent;
    NSString *repo = [exeDir stringByDeletingLastPathComponent].stringByDeletingLastPathComponent;
    NSString *p = [repo stringByAppendingPathComponent:@"engine/scripts/export-app.sh"];
    if ([NSFileManager.defaultManager isExecutableFileAtPath:p]) return p;
    return nil;
}

- (void)showRecent:(NSButton *)b {
    NSArray *rec = [NSUserDefaults.standardUserDefaults arrayForKey:@"recentProjects"] ?: @[];
    if (!rec.count) {
        self.status.stringValue = @"还没有打开过别的工程";
        return;
    }
    NSMenu *m = [NSMenu new];
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *p in rec) {
        BOOL isDir = NO;
        BOOL alive = [fm fileExistsAtPath:p isDirectory:&isDir] && isDir;
        NSMenuItem *it = [[NSMenuItem alloc]
            initWithTitle:[NSString stringWithFormat:@"%@%@", p.lastPathComponent, alive ? @"" : @"（已失效）"]
                   action:@selector(openRecent:)
            keyEquivalent:@""];
        it.target = self;
        it.representedObject = p;
        it.enabled = alive;
        it.toolTip = p;
        [m addItem:it];
    }
    [m popUpMenuPositioningItem:nil atLocation:NSMakePoint(0, b.bounds.size.height + 4) inView:b];
}

- (void)openRecent:(NSMenuItem *)mi {
    NSString *p = mi.representedObject;
    if (p) {
        [self loadProject:p];
        self.status.stringValue = [NSString stringWithFormat:@"已打开 %@", p.lastPathComponent];
    }
}

- (NSString *)pspTemplate {
    NSFileManager *fm = NSFileManager.defaultManager;
    BOOL isDir = NO;
    NSMutableArray *cands = [NSMutableArray array];

    NSString *res = NSBundle.mainBundle.resourcePath;      // App 内置
    if (res) [cands addObject:[res stringByAppendingPathComponent:@"psp-template"]];

    NSString *exeDir = NSBundle.mainBundle.executablePath.stringByDeletingLastPathComponent;
    NSString *repo = [exeDir stringByDeletingLastPathComponent].stringByDeletingLastPathComponent;
    [cands addObject:[repo stringByAppendingPathComponent:@"engine/psp-template"]];

    NSString *saved = [NSUserDefaults.standardUserDefaults stringForKey:@"pspTemplate"];
    if (saved.length) [cands addObject:saved];

    for (NSString *c in cands) {
        if ([fm fileExistsAtPath:[c stringByAppendingPathComponent:@"PSP_GAME"] isDirectory:&isDir] && isDir)
            return c;
    }

    // 都没有才让用户选
    NSAlert *a = [NSAlert new];
    a.messageText = @"找不到 PSP 模板";
    a.informativeText = @"请选择 PGM 原版里的 PSP(ISO) 文件夹（里面有 PSP_GAME）";
    [a addButtonWithTitle:@"选择…"];
    [a addButtonWithTitle:@"取消"];
    if ([a runModal] != NSAlertFirstButtonReturn) return nil;

    NSOpenPanel *op = [NSOpenPanel openPanel];
    op.canChooseDirectories = YES;
    op.canChooseFiles = NO;
    if ([op runModal] != NSModalResponseOK || !op.URL) return nil;
    if (![fm fileExistsAtPath:[op.URL.path stringByAppendingPathComponent:@"PSP_GAME"]]) return nil;
    [NSUserDefaults.standardUserDefaults setObject:op.URL.path forKey:@"pspTemplate"];
    return op.URL.path;
}

- (void)exportISO:(id)sender {
    if (!self.projectRoot) { self.status.stringValue = @"先打开一个工程"; return; }

    NSString *tpl = [self pspTemplate];
    if (!tpl) { self.status.stringValue = @"找不到 PSP 模板"; return; }

    NSString *script = nil;
    NSString *res = NSBundle.mainBundle.resourcePath;
    if (res) {
        NSString *p = [res stringByAppendingPathComponent:@"export-iso.sh"];
        if ([NSFileManager.defaultManager isExecutableFileAtPath:p]) script = p;
    }
    if (!script) {
        NSString *exeDir = NSBundle.mainBundle.executablePath.stringByDeletingLastPathComponent;
        NSString *repo = [exeDir stringByDeletingLastPathComponent].stringByDeletingLastPathComponent;
        NSString *p = [repo stringByAppendingPathComponent:@"engine/scripts/export-iso.sh"];
        if ([NSFileManager.defaultManager isExecutableFileAtPath:p]) script = p;
    }
    if (!script) { self.status.stringValue = @"找不到 export-iso.sh"; return; }

    // 文件名只用 ASCII，PSP 系统限制；全中文名字会变成一串下划线，这时退回 PGMGame
    NSMutableString *ascii = [NSMutableString string];
    BOOL meaningful = NO;
    for (NSUInteger i = 0; i < self.projectRoot.lastPathComponent.length; i++) {
        unichar c = [self.projectRoot.lastPathComponent characterAtIndex:i];
        if (c < 128) {
            [ascii appendFormat:@"%c", c];
            if ((c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z'))
                meaningful = YES;
        } else {
            [ascii appendString:@"_"];
        }
    }
    NSString *name = meaningful ? ascii : @"PGMGame";
    NSString *out = [NSHomeDirectory() stringByAppendingPathComponent:
                        [NSString stringWithFormat:@"Desktop/%@.iso", name]];

    ISOOptions *opt = [[ISOOptions alloc] initWithTitle:self.projectRoot.lastPathComponent];
    NSAlert *ask = [NSAlert new];
    ask.messageText = @"导出 PSP ISO";
    ask.informativeText = @"标题、图标和背景图会写进 ISO；不选就沿用模板里的默认图。";
    [ask addButtonWithTitle:@"导出"];
    [ask addButtonWithTitle:@"取消"];
    ask.accessoryView = opt.view;
    if ([ask runModal] != NSAlertFirstButtonReturn) return;

    NSString *title = opt.titleField.stringValue.length ? opt.titleField.stringValue : name;
    NSString *iconSrc = opt.iconPath, *bgSrc = opt.bgPath;

    self.status.stringValue = @"正在生成 ISO…（大约十几秒）";

    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        // 缩放到 PSP 要求的精确尺寸；失败就退回模板默认图
        NSString *iconOut = nil, *bgOut = nil;
        NSString *tmp = NSTemporaryDirectory();
        if (iconSrc.length) {
            NSString *p = [tmp stringByAppendingPathComponent:@"pgm_icon0.png"];
            if (saveScaledPNG(iconSrc, NSMakeSize(144, 80), p)) iconOut = p;
        }
        if (bgSrc.length) {
            NSString *p = [tmp stringByAppendingPathComponent:@"pgm_pic1.png"];
            if (saveScaledPNG(bgSrc, NSMakeSize(480, 272), p)) bgOut = p;
        }
        NSTask *t = [NSTask new];
        t.executableURL = [NSURL fileURLWithPath:@"/bin/sh"];
        t.arguments = @[ script, self.projectRoot, out, title, tpl,
                         iconOut ?: @"", bgOut ?: @"" ];
        NSPipe *pipe = [NSPipe pipe];
        t.standardOutput = pipe; t.standardError = pipe;
        BOOL ok = [t launchAndReturnError:NULL] && ([t waitUntilExit], t.terminationStatus == 0);
        NSData *d = [pipe.fileHandleForReading readDataToEndOfFile];
        NSString *log = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] ?: @"";
        dispatch_async(dispatch_get_main_queue(), ^{
            if (ok) {
                self.status.stringValue = [NSString stringWithFormat:@"ISO 已生成到桌面：%@", out.lastPathComponent];
                [NSWorkspace.sharedWorkspace selectFile:out inFileViewerRootedAtPath:@""];
            } else {
                self.status.stringValue = @"ISO 生成失败";
                NSAlert *e = [NSAlert new];
                e.messageText = @"导出 ISO 失败";
                e.informativeText = log.length > 1500 ? [log substringToIndex:1500] : log;
                [e runModal];
            }
        });
    });
}

- (void)exportGame:(id)sender {
    if (!self.projectRoot) {
        self.status.stringValue = @"先打开一个工程";
        return;
    }
    NSString *script = [self exportScriptPath];
    NSString *exeDir = NSBundle.mainBundle.executablePath.stringByDeletingLastPathComponent;
    NSString *engine = [exeDir stringByAppendingPathComponent:@"pgm-mac"];
    if (!script || ![NSFileManager.defaultManager isExecutableFileAtPath:engine]) {
        self.status.stringValue = @"找不到导出脚本或引擎";
        return;
    }

    NSAlert *a = [NSAlert new];
    a.messageText = @"导出游戏";
    a.informativeText = @"给这个游戏起个名字（就是 .app 的名字）：";
    [a addButtonWithTitle:@"下一步"];
    [a addButtonWithTitle:@"取消"];
    NSTextField *tf = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 260, 24)];
    tf.stringValue = self.projectRoot.lastPathComponent;
    a.accessoryView = tf;
    if ([a runModal] != NSAlertFirstButtonReturn) return;
    NSString *name = tf.stringValue.length ? tf.stringValue : @"MyGame";
    if (!validLeafName(name)) {
        self.status.stringValue = @"游戏名不能包含路径分隔符";
        return;
    }

    NSOpenPanel *op = [NSOpenPanel openPanel];
    op.canChooseDirectories = YES;
    op.canChooseFiles = NO;
    op.canCreateDirectories = YES;
    op.prompt = @"导出到这里";
    op.message = @"选一个文件夹放导出的 .app";
    if ([op runModal] != NSModalResponseOK || !op.URL) return;

    NSString *out = [[op.URL.path stringByAppendingPathComponent:name]
                        stringByAppendingPathExtension:@"app"];

    self.status.stringValue = @"正在导出…";
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        NSTask *t = [NSTask new];
        t.executableURL = [NSURL fileURLWithPath:@"/bin/sh"];
        t.arguments = @[ script, engine, self.projectRoot, out, name ];
        NSPipe *pipe = [NSPipe pipe];
        t.standardOutput = pipe;
        t.standardError = pipe;
        NSError *err = nil;
        BOOL ok = [t launchAndReturnError:&err] && ([t waitUntilExit], t.terminationStatus == 0);
        NSData *d = [pipe.fileHandleForReading readDataToEndOfFile];
        NSString *log = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] ?: @"";
        dispatch_async(dispatch_get_main_queue(), ^{
            if (ok) {
                self.status.stringValue = [NSString stringWithFormat:@"导出完成：%@", out];
                [NSWorkspace.sharedWorkspace selectFile:out inFileViewerRootedAtPath:@""];
            } else {
                self.status.stringValue = @"导出失败，看下面的提示";
                NSAlert *e2 = [NSAlert new];
                e2.messageText = @"导出失败";
                e2.informativeText = log.length > 2000 ? [log substringToIndex:2000] : log;
                [e2 runModal];
            }
        });
    });
}

- (void)openProject:(id)sender {
    NSOpenPanel *p = [NSOpenPanel openPanel];
    p.canChooseDirectories = YES;
    p.canChooseFiles = NO;
    p.message = @"选择 PGM 工程目录（含 bin/ 和 src/ 的那一层）";
    if ([p runModal] == NSModalResponseOK && p.URL)
        [self loadProject:p.URL.path];
}

#pragma mark - 表格

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tv {
    if (tv == self.fileTable) return self.scriptFiles.count;
    return self.categories.count;
}

- (NSView *)tableView:(NSTableView *)tv viewForTableColumn:(NSTableColumn *)col row:(NSInteger)row {
    NSTableCellView *v = [tv makeViewWithIdentifier:@"c" owner:self];
    if (!v) {
        v = [NSTableCellView new];
        v.identifier = @"c";
        NSTextField *tf = [NSTextField labelWithString:@""];
        tf.frame = NSMakeRect(10, 4, 150, 18);
        tf.font = [NSFont systemFontOfSize:13];
        tf.tag = 1;
        [v addSubview:tf];
        v.textField = tf;
    }
    if (tv == self.fileTable) {
        NSString *f = self.scriptFiles[row];
        v.textField.stringValue = f.lastPathComponent;
        v.textField.textColor = [f isEqualToString:self.curScript] ? NSColor.controlAccentColor
                                                                   : NSColor.labelColor;
        return v;
    }
    NSString *cat = self.categories[row];
    v.textField.stringValue = [NSString stringWithFormat:@"%@  (%lu)", cat,
                               (unsigned long)self.assets[cat].count];
    return v;
}

- (void)tableViewSelectionDidChange:(NSNotification *)n {
    if (n.object == self.fileTable) {
        NSInteger r = self.fileTable.selectedRow;
        if (r >= 0) {
            [self openScript:self.scriptFiles[r]];
            [self.fileTable reloadData];
        }
        return;
    }
    NSInteger r = self.catTable.selectedRow;
    if (r < 0) return;
    self.selCat = r;
    [self rebuildGrid];
}

- (void)textDidChange:(NSNotification *)n {
    if (n.object != self.editor) return;
    self.dirty = YES;
    self.saveBtn.enabled = YES;
    HLApply(self.editor);
    [self updateTitle];
}

#pragma mark - 网格（手写，不用 NSCollectionView）

- (void)rebuildGrid {
    if (!self.gridDoc) return;
    for (NSView *v in self.gridDoc.subviews.copy) [v removeFromSuperview];
    if (self.selCat < 0 || self.selCat >= (NSInteger)self.categories.count) return;
    NSArray<AssetItem *> *all = self.assets[self.categories[self.selCat]];
    NSString *q = self.gridSearch.stringValue.lowercaseString;
    NSArray<AssetItem *> *list = all;
    if (q.length) {
        NSPredicate *p = [NSPredicate predicateWithBlock:^BOOL(AssetItem *ai, NSDictionary *b) {
            return [ai.name.lowercaseString containsString:q];
        }];
        list = [all filteredArrayUsingPredicate:p];
    }
    self.gridCount.stringValue = (q.length && list.count != all.count)
        ? [NSString stringWithFormat:@"%ld / %ld 项", (long)list.count, (long)all.count]
        : [NSString stringWithFormat:@"%ld 项", (long)all.count];
    CGFloat clipW = self.gridScroll.contentView.bounds.size.width;
    if (clipW < 10) clipW = 600;
    CGFloat z = self.gridZoom ? self.gridZoom.doubleValue : 132;
    CGFloat tileW = z, tileH = z - 16, pad = 10;
    NSInteger cols = MAX(1, (NSInteger)((clipW - pad) / (tileW + pad)));
    NSInteger rows = (list.count + cols - 1) / cols;
    CGFloat totalH = pad + rows * (tileH + pad);
    self.gridDoc.frame = NSMakeRect(0, 0, clipW, MAX(totalH, self.gridScroll.contentView.bounds.size.height));

    for (NSInteger k = 0; k < (NSInteger)list.count; k++) {
        AssetItem *ai = list[k];
        NSInteger idx = (list == all) ? k : [all indexOfObject:ai];
        NSInteger cx = k % cols, cy = k / cols;
        NSRect fr = NSMakeRect(pad + cx * (tileW + pad), pad + cy * (tileH + pad), tileW, tileH);

        NSButton *b = [[NSButton alloc] initWithFrame:fr];
        b.bordered = NO;
        b.imagePosition = NSImageAbove;
        b.imageScaling = NSImageScaleProportionallyUpOrDown;
        b.image = ai.thumb;
        b.target = self;
        b.action = @selector(tileClicked:);
        b.tag = idx;
        b.toolTip = ai.name;

        NSString *shown = ai.name.stringByDeletingPathExtension;
        if (isAudio(ai.path)) {
            BOOL playing = self.playingPath && [self.playingPath isEqualToString:ai.path] && self.player.isPlaying;
            shown = [NSString stringWithFormat:@"%@ %@", playing ? @"■" : @"▶", shown];
        }
        NSMutableParagraphStyle *ps = [NSMutableParagraphStyle new];
        ps.alignment = NSTextAlignmentCenter;
        ps.lineBreakMode = NSLineBreakByTruncatingMiddle;
        b.attributedTitle = [[NSAttributedString alloc]
            initWithString:shown
                attributes:@{ NSFontAttributeName: [NSFont systemFontOfSize:10],
                              NSForegroundColorAttributeName: (idx == self.selItem ? NSColor.controlAccentColor
                                                                                : NSColor.secondaryLabelColor),
                              NSParagraphStyleAttributeName: ps }];
        NSMenu *menu = [NSMenu new];
        NSMenuItem *it1 = [[NSMenuItem alloc] initWithTitle:@"在访达中显示"
                                                     action:@selector(revealAsset:)
                                              keyEquivalent:@""];
        it1.target = self; it1.tag = k;
        [menu addItem:it1];
        NSMenuItem *it2 = [[NSMenuItem alloc] initWithTitle:@"删除文件"
                                                     action:@selector(deleteAsset:)
                                              keyEquivalent:@""];
        it2.target = self; it2.tag = k;
        [menu addItem:it2];
        b.menu = menu;

        [self.gridDoc addSubview:b];
    }
}

- (void)searchChanged:(id)sender {
    [self rebuildGrid];
}

- (void)zoomChanged:(id)sender {
    [self rebuildGrid];
}

- (void)revealAsset:(NSMenuItem *)mi {
    NSArray<AssetItem *> *list = self.assets[self.categories[self.selCat]];
    if (mi.tag < 0 || mi.tag >= (NSInteger)list.count) return;
    [NSWorkspace.sharedWorkspace selectFile:list[mi.tag].path inFileViewerRootedAtPath:@""];
}

- (void)deleteAsset:(NSMenuItem *)mi {
    NSArray<AssetItem *> *list = self.assets[self.categories[self.selCat]];
    if (mi.tag < 0 || mi.tag >= (NSInteger)list.count) return;
    AssetItem *ai = list[mi.tag];

    NSAlert *a = [NSAlert new];
    a.messageText = @"删除文件";
    a.informativeText = [NSString stringWithFormat:@"确定删除「%@」吗？\n\n这个操作不可撤销。", ai.name];
    [a addButtonWithTitle:@"删除"];
    [a addButtonWithTitle:@"取消"];
    a.alertStyle = NSAlertStyleWarning;
    if ([a runModal] != NSAlertFirstButtonReturn) return;

    NSError *err = nil;
    if (![NSFileManager.defaultManager removeItemAtPath:ai.path error:&err]) {
        NSAlert *e = [NSAlert new];
        e.messageText = @"删除失败";
        e.informativeText = err.localizedDescription ?: @"";
        [e runModal];
        return;
    }
    [self reloadAssetList];
    self.status.stringValue = [NSString stringWithFormat:@"已删除 %@", ai.name];
}

- (void)importFiles:(NSArray<NSURL *> *)urls {
    if (!self.projectRoot) return;
    NSString *cat = (self.selCat >= 0 && self.selCat < (NSInteger)self.categories.count)
                    ? self.categories[self.selCat] : @"bg";
    NSArray *imgCats  = @[@"bg", @"fg", @"title", @"gallery", @"rule"];
    NSArray *audioMap = @[@"音乐", @"音效", @"语音"];

    NSString *sub = nil;
    if ([audioMap containsObject:cat]) {
        sub = [NSString stringWithFormat:@"bin/data/%@",
               [cat isEqualToString:@"音乐"] ? @"bgm" : ([cat isEqualToString:@"音效"] ? @"sound" : @"voice")];
    } else if ([imgCats containsObject:cat]) {
        sub = [NSString stringWithFormat:@"src/files/%@", cat];
    } else {
        self.status.stringValue = @"这个分类不能拖入，先选 bg / fg / 音乐 之类的";
        return;
    }

    NSString *dir = [self.projectRoot stringByAppendingPathComponent:sub];
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];

    NSInteger ok = 0, skipped = 0;
    BOOL audioCat = [audioMap containsObject:cat];
    for (NSURL *u in urls) {
        NSString *name = u.lastPathComponent;
        if (!name.length || [name hasPrefix:@"."]) { skipped++; continue; }
        // 图片分类只收图片，音频分类只收音频
        if (audioCat ? !isAudio(name) : !isImage(name)) { skipped++; continue; }

        NSString *dst = [dir stringByAppendingPathComponent:name];
        if ([u.path isEqualToString:dst]) { ok++; continue; }  // 拖的是同一个文件，别删它

        // 先拷到临时名，成功后再替换，拷贝失败也不会毁掉原文件
        NSString *tmp = [dir stringByAppendingPathComponent:
            [NSString stringWithFormat:@".import-%@.tmp", NSUUID.UUID.UUIDString]];
        if (![fm copyItemAtPath:u.path toPath:tmp error:NULL]) { skipped++; continue; }
        BOOL wrote;
        if ([fm fileExistsAtPath:dst]) {
            wrote = [fm replaceItemAtURL:[NSURL fileURLWithPath:dst]
                          withItemAtURL:[NSURL fileURLWithPath:tmp]
                         backupItemName:nil options:0
                        resultingItemURL:NULL error:NULL];
        } else {
            wrote = [fm moveItemAtPath:tmp toPath:dst error:NULL];
        }
        if (wrote) ok++;
        else { [fm removeItemAtPath:tmp error:NULL]; skipped++; }
    }
    [self reloadAssetList];
    self.status.stringValue = skipped
        ? [NSString stringWithFormat:@"导入 %ld 个文件到 %@，跳过 %ld 个", (long)ok, sub, (long)skipped]
        : [NSString stringWithFormat:@"导入 %ld 个文件到 %@", (long)ok, sub];
}

- (void)tileClicked:(NSButton *)b {
    NSArray<AssetItem *> *list = self.assets[self.categories[self.selCat]];
    if (b.tag < 0 || b.tag >= (NSInteger)list.count) return;
    self.selItem = b.tag;
    AssetItem *ai = list[b.tag];

    NSPasteboard *pb = NSPasteboard.generalPasteboard;
    [pb clearContents];
    [pb setString:ai.command forType:NSPasteboardTypeString];
    NSString *hint = @"已复制";

    NSString *cat = self.categories[self.selCat];
    if (isAudio(ai.path)) {
        BOOL isMusic = [cat isEqualToString:@"音乐"];
        if (isMusic && self.player.isPlaying && [self.playingPath isEqualToString:ai.path]) {
            [self.player pause];
            self.playingPath = nil;
            hint = @"已复制 · 已暂停";
        } else {
            self.player = nil;
            self.player = [[AVAudioPlayer alloc] initWithContentsOfURL:[NSURL fileURLWithPath:ai.path]
                                                                 error:NULL];
            if (self.player) {
                [self.player play];
                self.playingPath = ai.path;
                hint = [NSString stringWithFormat:@"已复制 · 播放中 (%.1fs)", self.player.duration];
            } else {
                NSString *ext = ai.path.pathExtension.lowercaseString;
                NSDictionary *attr = [NSFileManager.defaultManager
                    attributesOfItemAtPath:ai.path error:NULL];
                long long sz = [attr[NSFileSize] longLongValue];
                NSString *why;
                if ([ext isEqualToString:@"ogg"])      why = @"macOS 不支持 ogg";
                else if (sz < 100)                      why = @"文件是空的或损坏";
                else                                    why = @"这个文件解不开";
                hint = [NSString stringWithFormat:@"已复制 · 无法播放（%@）", why];
            }
        }
    }
    self.status.stringValue = [NSString stringWithFormat:@"%@：%@", hint, ai.command];
    [self rebuildGrid];
}

- (void)buildLayoutTabIn:(NSView *)cv body:(NSRect)body {
    self.layoutView = [[NSView alloc] initWithFrame:body];
    self.layoutView.autoresizingMask = NSViewWidthSizable|NSViewHeightSizable;
    self.layoutView.hidden = YES;
    [cv addSubview:self.layoutView];

    self.swapSpecs = @[
        @{ @"title": @"对话框",     @"file": @"msgbox01.png",    @"w": @480, @"h": @80  },
        @{ @"title": @"选项背景",   @"file": @"ramus_bg.png",    @"w": @480, @"h": @116 },
        @{ @"title": @"手型图标",   @"file": @"hand_icon02.png", @"w": @32,  @"h": @32  },
    ];

    self.layoutValues = [NSMutableDictionary dictionary];
    self.layoutReadouts = [NSMutableDictionary dictionary];
    self.layoutSliders = [NSMutableDictionary dictionary];
    self.layoutRows = [NSMutableArray array];

    self.layoutSections = @[
        @{ @"title": @"素材替换", @"rows": @[] },
        @{ @"title": @"对话框", @"rows": @[
            @[@"MSGBOX_DY", @0, @272, @"框位置"],
            @[@"DIALOG_NAME_DX", @0, @480, @"人名左"],
            @[@"DIALOG_NAME_DY", @0, @272, @"人名上"],
            @[@"MSGTEXT_DX", @0, @480, @"正文左"],
            @[@"MSGTEXT_DY", @0, @272, @"正文上"],
            @[@"MSGTEXT_LINELEN", @8, @40, @"每行字数"],
        ]},
        @{ @"title": @"选项", @"rows": @[
            @[@"RAMUS_BUTTON_BG_DY", @0, @272, @"起始位置"],
            @[@"RAMUS_BUTTON_STEP_DY", @20, @100, @"行距"],
            @[@"RAMUS_BUTTON_DX", @0, @240, @"文字左"],
            @[@"RAMUS_ICON_DY", @0, @272, @"手型位置"],
        ]},
        @{ @"title": @"标题", @"rows": @[
            @[@"TITLE_BUTTON_DX", @0, @480, @"按钮左"],
            @[@"TITLE_BUTTON_DY", @0, @272, @"按钮上"],
            @[@"TITLE_BUTTON_STEP_DY", @10, @120, @"纵向间隔"],
        ]},
        @{ @"title": @"菜单/回想", @"rows": @[
            @[@"MENU_BUTTON_DX", @0, @480, @"菜单左"],
            @[@"MENU_BUTTON_DY", @0, @272, @"菜单上"],
            @[@"MENU_BUTTON_STEP_DY", @10, @60, @"按钮行距"],
            @[@"HISTORY_TEXT_DX", @0, @480, @"回想左"],
            @[@"HISTORY_TEXT_DY", @0, @272, @"回想上"],
        ]},
    ];
    self.curSection = 1;

    // 顶栏：分组切换 + 预览偏移
    NSSegmentedControl *sec = [[NSSegmentedControl alloc] initWithFrame:
        NSMakeRect(12, body.size.height - 34, 370, 28)];
    sec.segmentCount = self.layoutSections.count;
    for (NSUInteger i = 0; i < self.layoutSections.count; i++)
        [sec setLabel:self.layoutSections[i][@"title"] forSegment:i];
    sec.selectedSegment = 1;
    sec.target = self;
    sec.action = @selector(sectionChanged:);
    sec.autoresizingMask = NSViewMinYMargin;
    [self.layoutView addSubview:sec];

    // 预览选项数（1~4）——决定预览里画几个选项框
    NSTextField *ocLbl = [NSTextField labelWithString:@"预览选项数"];
    ocLbl.frame = NSMakeRect(394, body.size.height - 30, 74, 18);
    ocLbl.font = [NSFont systemFontOfSize:11];
    ocLbl.textColor = NSColor.secondaryLabelColor;
    ocLbl.autoresizingMask = NSViewMinYMargin;
    [self.layoutView addSubview:ocLbl];

    NSSegmentedControl *oc = [[NSSegmentedControl alloc] initWithFrame:
        NSMakeRect(470, body.size.height - 34, 124, 26)];
    oc.segmentCount = 4;
    for (int i = 0; i < 4; i++)
        [oc setLabel:[NSString stringWithFormat:@"%d", i + 1] forSegment:i];
    oc.selectedSegment = 1;
    oc.target = self;
    oc.action = @selector(optionCountChanged:);
    oc.autoresizingMask = NSViewMinYMargin;
    [self.layoutView addSubview:oc];

    NSButton *handChk = [NSButton checkboxWithTitle:@"显示手型"
                                             target:self action:@selector(handToggle:)];
    handChk.frame = NSMakeRect(608, body.size.height - 33, 104, 22);
    handChk.state = NSControlStateValueOn;
    handChk.autoresizingMask = NSViewMinYMargin;
    [self.layoutView addSubview:handChk];

    self.fitWarning = [[PGMPassLabel alloc] initWithFrame:
        NSMakeRect(716, body.size.height - 30, MAX(body.size.width - 716 - 230, 80), 18)];
    self.fitWarning.stringValue = @"";
    self.fitWarning.bezeled = NO;
    self.fitWarning.drawsBackground = NO;
    self.fitWarning.editable = NO;
    self.fitWarning.selectable = NO;
    self.fitWarning.font = [NSFont systemFontOfSize:11];
    self.fitWarning.textColor = NSColor.systemRedColor;
    self.fitWarning.autoresizingMask = NSViewWidthSizable|NSViewMinYMargin;
    [self.layoutView addSubview:self.fitWarning];

    NSTextField *offLbl = [NSTextField labelWithString:@"预览偏移"];
    offLbl.frame = NSMakeRect(body.size.width - 216, body.size.height - 30, 62, 18);
    offLbl.font = [NSFont systemFontOfSize:11];
    offLbl.textColor = NSColor.secondaryLabelColor;
    offLbl.autoresizingMask = NSViewMinXMargin|NSViewMinYMargin;
    [self.layoutView addSubview:offLbl];

    NSStepper *stepper = [[NSStepper alloc] initWithFrame:
        NSMakeRect(body.size.width - 60, body.size.height - 33, 20, 26)];
    stepper.minValue = -8; stepper.maxValue = 8; stepper.increment = 1;
    stepper.target = self;
    stepper.action = @selector(previewOffsetChanged:);
    stepper.autoresizingMask = NSViewMinXMargin|NSViewMinYMargin;
    [self.layoutView addSubview:stepper];

    self.previewOffsetLabel = [NSTextField labelWithString:@"0"];
    self.previewOffsetLabel.frame = NSMakeRect(body.size.width - 96, body.size.height - 30, 30, 18);
    self.previewOffsetLabel.font = [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightMedium];
    self.previewOffsetLabel.alignment = NSTextAlignmentRight;
    self.previewOffsetLabel.autoresizingMask = NSViewMinXMargin|NSViewMinYMargin;
    [self.layoutView addSubview:self.previewOffsetLabel];

    // 左面板（可滚动）
    self.layoutDoc = [[PGMFlippedView alloc] initWithFrame:NSMakeRect(0, 0, 430, 400)];
    NSScrollView *sv = [[NSScrollView alloc] initWithFrame:
        NSMakeRect(0, 0, 430, body.size.height - 42)];
    sv.hasVerticalScroller = YES;
    sv.drawsBackground = NO;
    sv.documentView = self.layoutDoc;
    [self.layoutView addSubview:sv];
    self.layoutPanel = sv;

    // 右侧预览
    Class dv = NSClassFromString(@"PGMDivider");
    self.layoutDivider = [[dv alloc] initWithFrame:NSMakeRect(430, 0, 6, body.size.height - 42)];
    self.layoutDivider.autoresizingMask = NSViewHeightSizable;
    __weak typeof(self) ws = self;
    self.layoutDivider.onDrag = ^(CGFloat x) {
        CGFloat w = MIN(MAX(x, 320), ws.layoutView.bounds.size.width - 260);
        ws.layoutPanelWidth = w;
        [ws layoutPanes];
    };
    [self.layoutView addSubview:self.layoutDivider];

    Class pv = NSClassFromString(@"PGMPreviewView");
    self.previewView = [[pv alloc] initWithFrame:NSMakeRect(0, 0, 10, 10)];
    [self.layoutView addSubview:(NSView *)self.previewView];

    self.layoutPanelWidth = 430;
    [self layoutPanes];
    [self rebuildLayoutRows];
}

- (void)selectTabIndex:(NSNumber *)n {
    self.tabs.selectedSegment = n.integerValue;
    [self switchTab:nil];
}

- (void)saveWindowImage {
    NSWindow *w = self.window;
    [w displayIfNeeded];
    CGImageRef img = CGWindowListCreateImage(CGRectNull,
        kCGWindowListOptionIncludingWindow, (CGWindowID)w.windowNumber,
        kCGWindowImageBoundsIgnoreFraming | kCGWindowImageBestResolution);
    if (!img) {
        fprintf(stdout, "  窗口截图失败（可能缺少屏幕录制权限）\n");
        fflush(stdout);
        return;
    }
    // 去掉标题栏：按"窗口高 - 内容区高"裁掉顶部
    size_t W = CGImageGetWidth(img), H = CGImageGetHeight(img);
    CGFloat titleH = w.frame.size.height - w.contentLayoutRect.size.height;
    size_t scale = (size_t)lround((double)W / MAX(w.frame.size.width, 1.0));
    if (scale < 1) scale = 1;
    size_t cut = (size_t)lround(titleH * (CGFloat)scale);
    if (cut < H) {
        CGImageRef cropped = CGImageCreateWithImageInRect(img,
            CGRectMake(0, cut, W, H - cut));
        CGImageRelease(img);
        img = cropped;
    }
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:img];
    CGImageRelease(img);
    NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    [png writeToFile:self.shotPath atomically:YES];
    fprintf(stdout, "  窗口截图: %s (%dx%d, %lu 字节)\n",
            self.shotPath.UTF8String, (int)rep.pixelsWide, (int)rep.pixelsHigh,
            (unsigned long)png.length);
    fflush(stdout);
}

- (void)quitForShot {
    [NSApp terminate:nil];
}

- (void)sectionChanged:(NSSegmentedControl *)sc {
    self.curSection = sc.selectedSegment;
    [self rebuildLayoutRows];
}

- (void)rebuildLayoutRows {
    NSView *doc = self.layoutDoc;
    if (!doc) return;
    for (NSView *v in doc.subviews.copy) [v removeFromSuperview];
    [self.layoutRows removeAllObjects];

    NSDictionary *sec = self.layoutSections[self.curSection];
    CGFloat y = 10;
    CGFloat pw = self.layoutPanelWidth;

    if (self.curSection == 0) {                       // 素材替换
        for (NSUInteger i = 0; i < self.swapSpecs.count; i++) {
            NSDictionary *d = self.swapSpecs[i];
            NSTextField *t = [NSTextField labelWithString:d[@"title"]];
            t.frame = NSMakeRect(16, y + 10, 76, 18);
            t.font = [NSFont systemFontOfSize:12];
            [doc addSubview:t];

            NSTextField *info = [NSTextField labelWithString:
                [NSString stringWithFormat:@"%@  (%@×%@)", d[@"file"], d[@"w"], d[@"h"]]];
            info.frame = NSMakeRect(96, y + 11, MAX(pw - 300, 120), 16);
            info.font = [NSFont monospacedSystemFontOfSize:10 weight:NSFontWeightRegular];
            info.textColor = NSColor.secondaryLabelColor;
            info.lineBreakMode = NSLineBreakByTruncatingMiddle;
            [doc addSubview:info];

            NSButton *sw = [NSButton buttonWithTitle:@"换图片…" target:self action:@selector(swapAsset:)];
            sw.frame = NSMakeRect(pw - 168, y + 4, 92, 28);
            sw.tag = i;
            [doc addSubview:sw];

            NSButton *rs = [NSButton buttonWithTitle:@"恢复" target:self action:@selector(restoreAsset:)];
            rs.frame = NSMakeRect(pw - 72, y + 4, 60, 28);
            rs.tag = i;
            rs.toolTip = @"换回 PGM 自带的原始素材";
            [doc addSubview:rs];
            y += 40;
        }
        doc.frame = NSMakeRect(0, 0, pw, y + 10);
        return;
    }

    for (NSArray *k in sec[@"rows"]) {
        NSTextField *lbl = [NSTextField labelWithString:k[3]];
        lbl.frame = NSMakeRect(16, y + 10, 84, 18);
        lbl.font = [NSFont systemFontOfSize:12];
        [doc addSubview:lbl];

        NSSlider *sl = [[NSSlider alloc] initWithFrame:NSMakeRect(104, y + 6, 200, 26)];
        sl.minValue = [k[1] doubleValue];
        sl.maxValue = [k[2] doubleValue];
        sl.identifier = k[0];
        sl.target = self;
        sl.action = @selector(layoutSliderChanged:);
        sl.continuous = YES;
        [doc addSubview:sl];

        NSTextField *val = [[NSTextField alloc] initWithFrame:NSMakeRect(0, y + 9, 64, 20)];
        val.identifier = k[0];
        val.bezeled = YES;
        val.bezelStyle = NSTextFieldRoundedBezel;
        val.font = [NSFont monospacedSystemFontOfSize:13 weight:NSFontWeightMedium];
        val.alignment = NSTextAlignmentRight;
        val.toolTip = k[0];
        val.target = self;
        val.action = @selector(layoutValueEdited:);
        val.delegate = self;
        [doc addSubview:val];

        [self.layoutRows addObject:@[ sl, val, lbl ]];
        self.layoutReadouts[k[0]] = val;
        self.layoutSliders[k[0]] = sl;
        if (!self.layoutValues[k[0]]) {
            NSDictionary *fwDefaults = @{
                @"MENU_BUTTON_DX": @210, @"MENU_BUTTON_DY": @80, @"MENU_BUTTON_STEP_DY": @26,
                @"HISTORY_TEXT_DX": @62, @"HISTORY_TEXT_DY": @46,
                @"TITLE_BUTTON_DX": @200, @"TITLE_BUTTON_DY": @110, @"TITLE_BUTTON_STEP_DY": @78,
            };
            NSNumber *dv = fwDefaults[k[0]];
            self.layoutValues[k[0]] = dv ? dv : @(sl.minValue);
        }
        y += 44;
    }
    doc.frame = NSMakeRect(0, 0, pw, y + 10);

    // 应用已读到的值
    for (NSString *key in self.layoutSliders) {
        NSNumber *v = self.layoutValues[key];
        if (v) {
            self.layoutSliders[key].doubleValue = v.doubleValue;
            self.layoutReadouts[key].stringValue = [NSString stringWithFormat:@"%d", v.intValue];
        }
    }
    [self positionLayoutRows];
    [self.previewView setValue:self.layoutValues forKey:@"values"];
    [self.previewView setValue:@(self.curSection) forKey:@"activeSection"];
    if (getenv("PGM_STUDIO_DEBUG"))
        fprintf(stdout, "  [预览] 分组=%ld 框=%d 人名=%d,%d 正文=%d,%d 选项=%d/%d\n",
                (long)self.curSection,
                [self.layoutValues[@"MSGBOX_DY"] intValue],
                [self.layoutValues[@"DIALOG_NAME_DX"] intValue],
                [self.layoutValues[@"DIALOG_NAME_DY"] intValue],
                [self.layoutValues[@"MSGTEXT_DX"] intValue],
                [self.layoutValues[@"MSGTEXT_DY"] intValue],
                [self.layoutValues[@"RAMUS_BUTTON_BG_DY"] intValue],
                [self.layoutValues[@"RAMUS_BUTTON_STEP_DY"] intValue]);
    [self updateFitWarning];
    [(NSView *)self.previewView setNeedsDisplay:YES];
}

- (void)positionLayoutRows {
    CGFloat pw = MAX(self.layoutPanelWidth, 320);
    if (self.layoutDoc) self.layoutDoc.frame =
        NSMakeRect(0, 0, pw, self.layoutDoc.frame.size.height);
    CGFloat valW = 64, valX = pw - valW - 12;
    CGFloat sliderX = 104, sliderW = MAX(valX - sliderX - 10, 80);
    for (NSArray *row in self.layoutRows) {
        NSSlider *sl = row[0];
        NSTextField *val = row[1];
        sl.frame = NSMakeRect(sliderX, sl.frame.origin.y, sliderW, 26);
        val.frame = NSMakeRect(valX, val.frame.origin.y, valW, 20);
    }
}


- (void)layoutSliderChanged:(NSSlider *)sl {
    self.layoutValues[sl.identifier] = @(sl.doubleValue);
    NSTextField *val = self.layoutReadouts[sl.identifier];
    val.stringValue = [NSString stringWithFormat:@"%d", (int)sl.doubleValue];
    [self.previewView setValue:self.layoutValues forKey:@"values"];
    [(NSView *)self.previewView setNeedsDisplay:YES];
    self.layoutDirty = YES;
    self.saveBtn.enabled = YES;
    [self updateFitWarning];
    [self updateTitle];
}

- (void)applyLayoutText:(NSTextField *)tf {
    NSSlider *sl = self.layoutSliders[tf.identifier];
    if (!sl) return;
    NSScanner *sc = [NSScanner scannerWithString:tf.stringValue];
    long long v = 0;
    BOOL ok = [sc scanLongLong:&v] && sc.isAtEnd;
    if (!ok) v = (long long)sl.doubleValue;
    v = MAX((long long)sl.minValue, MIN((long long)sl.maxValue, v));
    sl.doubleValue = (double)v;
    self.layoutValues[tf.identifier] = @(v);
    tf.stringValue = [NSString stringWithFormat:@"%lld", v];
    [self.previewView setValue:self.layoutValues forKey:@"values"];
    [(NSView *)self.previewView setNeedsDisplay:YES];
    self.layoutDirty = YES;
    self.saveBtn.enabled = YES;
    [self updateFitWarning];
    [self updateTitle];
}

- (void)layoutValueEdited:(NSTextField *)tf {
    [self applyLayoutText:tf];
}

- (void)controlTextDidEndEditing:(NSNotification *)note {
    id obj = note.object;
    if ([obj isKindOfClass:NSTextField.class] && self.layoutSliders[((NSTextField *)obj).identifier])
        [self applyLayoutText:(NSTextField *)obj];
}

- (void)loadGameFont {
    NSString *fp = [self.projectRoot stringByAppendingPathComponent:@"bin/data/font/fz.ttf"];
    if (![NSFileManager.defaultManager fileExistsAtPath:fp]) return;
    NSURL *url = [NSURL fileURLWithPath:fp];
    CFArrayRef descs = CTFontManagerCreateFontDescriptorsFromURL((__bridge CFURLRef)url);
    if (!descs) return;
    if (CFArrayGetCount(descs) > 0) {
        CTFontDescriptorRef d = (CTFontDescriptorRef)CFArrayGetValueAtIndex(descs, 0);
        CTFontRef ct = CTFontCreateWithFontDescriptor(d, 15.0, NULL);
        NSFont *f = (__bridge_transfer NSFont *)ct;
        [self.previewView setValue:f forKey:@"gameFont"];
        fprintf(stdout, "  预览字体: %s\n", f.fontName.UTF8String);
    }
    CFRelease(descs);
    [(NSView *)self.previewView setNeedsDisplay:YES];
}

- (void)loadPreviewImages {
    NSString *sys = [self.projectRoot stringByAppendingPathComponent:@"src/files/system"];
    NSImage *(^img)(NSString *) = ^NSImage *(NSString *n) {
        NSString *p = [sys stringByAppendingPathComponent:n];
        return [NSImage.alloc initWithContentsOfFile:p];
    };
    [self.previewView setValue:img(@"msgbox01.png") forKey:@"msgboxImage"];
    [self.previewView setValue:img(@"ramus_bg.png")  forKey:@"ramusImage"];
    [self.previewView setValue:img(@"hand_icon02.png") forKey:@"handImage"];
    self.previewOptionCount = 2;
    [self.previewView setValue:@(2) forKey:@"optionCount"];
    [(NSView *)self.previewView setNeedsDisplay:YES];
}

- (void)layoutPanes {
    if (!self.layoutView) return;
    CGFloat W = self.layoutView.bounds.size.width;
    CGFloat H = self.layoutView.bounds.size.height - 38;
    CGFloat pw = MAX(self.layoutPanelWidth, 360);

    [self positionLayoutRows];
    self.layoutPanel.frame = NSMakeRect(0, 0, pw, H);
    self.layoutDivider.frame = NSMakeRect(pw, 0, 6, H);
    NSView *pv = (NSView *)self.previewView;
    pv.frame = NSMakeRect(pw + 6, 0, MAX(W - pw - 6, 10), H);
    [pv setNeedsDisplay:YES];
}

- (void)restoreAsset:(NSButton *)b {
    if (b.tag < 0 || b.tag >= (NSInteger)self.swapSpecs.count) return;
    NSDictionary *d = self.swapSpecs[b.tag];
    NSString *fname = d[@"file"];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *dir = [self.projectRoot stringByAppendingPathComponent:@"src/files/system"];
    NSString *dst = [dir stringByAppendingPathComponent:fname];
    NSString *bak = [dir stringByAppendingPathComponent:
        [[fname stringByDeletingPathExtension] stringByAppendingString:@"_orig.png"]];
    NSString *from = nil;
    if ([fm fileExistsAtPath:bak]) {
        from = bak;
    } else {
        NSString *tpl = [self templateRoot];
        NSString *p = [tpl stringByAppendingPathComponent:
                        [@"src/files/system" stringByAppendingPathComponent:fname]];
        if ([fm fileExistsAtPath:p]) from = p;
    }
    if (!from) {
        NSAlert *a = [NSAlert new];
        a.messageText = @"找不到原始素材";
        a.informativeText = [NSString stringWithFormat:@"没有 %@ 的备份，也没有模板副本。", fname];
        [a runModal];
        return;
    }
    if (!replaceFileWithCopy(from, dst)) {
        self.status.stringValue = @"恢复失败";
        return;
    }
    [self loadPreviewImages];
    [self rebuildGrid];
    self.status.stringValue = [NSString stringWithFormat:@"已恢复 %@", fname];
}

- (void)swapAsset:(NSButton *)b {
    if (b.tag < 0 || b.tag >= (NSInteger)self.swapSpecs.count) return;
    NSDictionary *d = self.swapSpecs[b.tag];
    NSString *fname = d[@"file"];
    CGFloat needW = [d[@"w"] doubleValue], needH = [d[@"h"] doubleValue];

    NSOpenPanel *op = [NSOpenPanel openPanel];
    op.canChooseFiles = YES;
    op.canChooseDirectories = NO;
    restrictToImages(op);
    op.message = [NSString stringWithFormat:@"选择新的「%@」图片（需要 %.0f×%.0f）",
                  d[@"title"], needW, needH];
    if ([op runModal] != NSModalResponseOK || !op.URL) return;

    NSString *src = op.URL.path;
    NSSize sz = imageSizeAtPath(src);
    NSSize target = NSMakeSize(needW, needH);
    NSRect crop = NSZeroRect;

    if (!NSEqualSizes(sz, target)) {
        NSInteger nH = (sz.width  > needW && fmod(sz.width,  needW) == 0) ? (NSInteger)lround(sz.width  / needW) : 0;
        NSInteger nV = (sz.height > needH && fmod(sz.height, needH) == 0) ? (NSInteger)lround(sz.height / needH) : 0;
        NSInteger n  = MAX(nH, nV);

        if (n >= 2 && (nH >= 2 || nV >= 2)) {
            NSAlert *a = [NSAlert new];
            a.messageText = @"这张图是多帧拼图";
            a.informativeText = [NSString stringWithFormat:
                @"原图 %.0f×%.0f，正好是 %.0f×%.0f 的 %ld 帧（%@排列）。\n\n选一帧裁出来用：",
                sz.width, sz.height, needW, needH, (long)n, (nH >= 2) ? @"水平" : @"垂直"];
            [a addButtonWithTitle:@"裁这一帧"];
            [a addButtonWithTitle:@"取消"];
            NSPopUpButton *pop = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 0, 200, 26)];
            for (NSInteger i2 = 0; i2 < n; i2++)
                [pop addItemWithTitle:[NSString stringWithFormat:@"第 %ld 帧", (long)(i2 + 1)]];
            a.accessoryView = pop;
            if ([a runModal] != NSAlertFirstButtonReturn) return;
            NSInteger idx = pop.indexOfSelectedItem;
            if (nH >= 2) crop = NSMakeRect(idx * needW, 0, needW, needH);
            else         crop = NSMakeRect(0, idx * needH, needW, needH);
        } else {
            NSAlert *a = [NSAlert new];
            a.messageText = @"尺寸不符";
            a.informativeText = [NSString stringWithFormat:
                @"「%@」需要 %.0f×%.0f，你选的是 %.0f×%.0f。\n\n要拉伸到正确尺寸吗？（可能变形）",
                d[@"title"], needW, needH, sz.width, sz.height];
            [a addButtonWithTitle:@"拉伸"];
            [a addButtonWithTitle:@"取消"];
            if ([a runModal] != NSAlertFirstButtonReturn) return;
        }
    }

    NSString *dir = [self.projectRoot stringByAppendingPathComponent:@"src/files/system"];
    NSString *dst = [dir stringByAppendingPathComponent:fname];
    NSString *bak = [dir stringByAppendingPathComponent:
        [[fname stringByDeletingPathExtension] stringByAppendingString:@"_orig.png"]];

    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm fileExistsAtPath:bak] && [fm fileExistsAtPath:dst])
        [fm copyItemAtPath:dst toPath:bak error:NULL];
    BOOL ok;
    if (crop.size.width > 0 || !NSEqualSizes(sz, target))
        ok = replaceFileWithData(dst, cropAndScale(src, crop, target));
    else
        ok = replaceFileWithCopy(src, dst);
    if (!ok) {
        self.status.stringValue = @"处理图片失败，素材未被改动";
        return;
    }
    [self loadPreviewImages];
    [self rebuildGrid];
    self.status.stringValue = [NSString stringWithFormat:
        @"已替换 %@，原图备份为 %@", fname, bak.lastPathComponent];
}

- (void)previewOffsetChanged:(NSStepper *)st {
    NSInteger v = (NSInteger)st.doubleValue;
    [NSUserDefaults.standardUserDefaults setInteger:v forKey:@"previewTextOffset"];
    [self.previewView setValue:@(v) forKey:@"textOffset"];
    self.previewOffsetLabel.stringValue = [NSString stringWithFormat:@"%ld", (long)v];
    [(NSView *)self.previewView setNeedsDisplay:YES];
}

- (void)handToggle:(NSButton *)b {
    self.showHandInGame = (b.state == NSControlStateValueOn);
    [self.previewView setValue:@(self.showHandInGame) forKey:@"showHand"];
    [(NSView *)self.previewView setNeedsDisplay:YES];
    self.layoutDirty = YES;
    self.saveBtn.enabled = YES;
    self.status.stringValue = self.showHandInGame
        ? @"游戏里会显示手型（⌘S 保存）"
        : @"游戏里不显示手型（⌘S 保存）";
    [self updateTitle];
}

- (void)updateFitWarning {
    if (!self.fitWarning) return;
    int msgDY = self.layoutValues[@"MSGBOX_DY"].intValue;
    int start = self.layoutValues[@"RAMUS_BUTTON_BG_DY"].intValue;
    int step  = self.layoutValues[@"RAMUS_BUTTON_STEP_DY"].intValue;
    NSInteger n = self.previewOptionCount;
    int lastBottom = start + (int)(n - 1) * step + 58;
    if (n > 1 && lastBottom > msgDY - 4) {
        self.fitWarning.stringValue = [NSString stringWithFormat:
            @"⚠︎ %ld 个选项会压到对话框（底 %d > 框顶 %d）", (long)n, lastBottom, msgDY];
    } else if (step < 58) {
        self.fitWarning.stringValue = @"⚠︎ 行距小于 58，选项会重叠";
    } else {
        self.fitWarning.stringValue = @"";
    }
}

- (void)optionCountChanged:(NSSegmentedControl *)sc {
    self.previewOptionCount = sc.selectedSegment + 1;
    [self.previewView setValue:@(self.previewOptionCount) forKey:@"optionCount"];
    [(NSView *)self.previewView setNeedsDisplay:YES];
    [self updateFitWarning];
}

- (void)loadLayoutConfig {
    if (!self.projectRoot) return;
    NSString *cfg = [self.projectRoot stringByAppendingPathComponent:@"src/user/config.lua"];
    NSString *text = [self readText:cfg];
    if (!text.length) {
        self.status.stringValue = @"没找到 src/user/config.lua";
        return;
    }

    // 遍历所有分组的键，不只当前显示的
    NSMutableArray *allKeys = [NSMutableArray array];
    for (NSDictionary *sec in self.layoutSections)
        for (NSArray *k in sec[@"rows"])
            [allKeys addObject:k[0]];

    for (NSString *key in allKeys) {
        NSRegularExpression *re = [NSRegularExpression
            regularExpressionWithPattern:[NSString stringWithFormat:@"(?m)^\\s*%@\\s*=\\s*([0-9]+)", key]
                                 options:0 error:NULL];
        NSTextCheckingResult *m = [re firstMatchInString:text options:0
                                                   range:NSMakeRange(0, text.length)];
        if (m)
            self.layoutValues[key] = @([[text substringWithRange:[m rangeAtIndex:1]] integerValue]);
    }

    // RAMUS_ICON（手型开关）
    {
        __block NSString *iconVal = nil;
        [text enumerateLinesUsingBlock:^(NSString *line, BOOL *stop) {
            NSString *t = [line stringByTrimmingCharactersInSet:
                           NSCharacterSet.whitespaceCharacterSet];
            if (![t hasPrefix:@"RAMUS_ICON"]) return;
            if ([t hasPrefix:@"RAMUS_ICON_"]) return;
            NSRange eq = [t rangeOfString:@"="];
            if (eq.location == NSNotFound) return;
            NSString *v = [[t substringFromIndex:eq.location + 1]
                           stringByTrimmingCharactersInSet:
                           NSCharacterSet.whitespaceCharacterSet];
            v = [v stringByReplacingOccurrencesOfString:@"\"" withString:@""];
            iconVal = v;
            *stop = YES;
        }];
        self.showHandInGame = !(iconVal && [iconVal isEqualToString:@"none.png"]);
        [self.previewView setValue:@(self.showHandInGame) forKey:@"showHand"];
        for (NSView *sub in self.layoutView.subviews) {
            if ([sub isKindOfClass:[NSButton class]] &&
                [[(NSButton *)sub title] isEqualToString:@"显示手型"])
                [(NSButton *)sub setState:self.showHandInGame ? NSControlStateValueOn
                                                              : NSControlStateValueOff];
        }
    }

    [self rebuildLayoutRows];
    self.layoutDirty = NO;
    [self updateTitle];
}

- (BOOL)saveLayoutConfig {
    if (!self.projectRoot) return NO;
    NSString *cfg = [self.projectRoot stringByAppendingPathComponent:@"src/user/config.lua"];
    NSMutableString *text = [[self readText:cfg] mutableCopy];
    if (!text.length) { self.status.stringValue = @"没有 config.lua 可写"; return NO; }
    for (NSString *key in self.layoutValues.allKeys) {
        NSRegularExpression *re = [NSRegularExpression
            regularExpressionWithPattern:[NSString stringWithFormat:@"(?m)^(\\s*%@\\s*=\\s*)([0-9]+)", key]
                                 options:0 error:NULL];
        NSString *rep = [NSString stringWithFormat:@"$1%d", self.layoutValues[key].intValue];
        NSRange r = NSMakeRange(0, text.length);
        if ([re firstMatchInString:text options:0 range:r])
            [re replaceMatchesInString:text options:0 range:r withTemplate:rep];
        else
            [text appendFormat:@"\n%@ = %d\n", key, self.layoutValues[key].intValue];
    }
    // 手型开关 → RAMUS_ICON
    {
        NSString *icon = self.showHandInGame ? @"hand_icon02.png" : @"none.png";
        NSRegularExpression *re = [NSRegularExpression
            regularExpressionWithPattern:@"(?m)^(\\s*RAMUS_ICON\\s*=\\s*)\"[^\"]*\""
                                 options:0 error:NULL];
        NSRange r = NSMakeRange(0, text.length);
        NSString *rep = [NSString stringWithFormat:@"$1\"%@\"", icon];
        if ([re firstMatchInString:text options:0 range:r])
            [re replaceMatchesInString:text options:0 range:r withTemplate:rep];
        else
            [text appendFormat:@"\nRAMUS_ICON = \"%@\"\n", icon];
    }

    NSError *err = nil;
    if (![text writeToFile:cfg atomically:YES encoding:NSUTF8StringEncoding error:&err]) {
        self.status.stringValue = [NSString stringWithFormat:@"写入失败：%@", err.localizedDescription];
        return NO;
    }
    self.layoutDirty = NO;
    self.status.stringValue = @"布局已写入 config.lua，重新运行即可生效";
    [self updateTitle];
    return YES;
}

@end


@interface PGMAppDelegate : NSObject <NSApplicationDelegate>
@end
@implementation PGMAppDelegate

// 关掉最后一个窗口就退出，别留在 Dock 里
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender {
    return YES;
}

// 点 Dock 图标时把窗口叫回来（万一还有窗口）
- (BOOL)applicationShouldHandleReopen:(NSApplication *)sender hasVisibleWindows:(BOOL)flag {
    if (!flag) {
        for (NSWindow *w in sender.windows) {
            [w makeKeyAndOrderFront:nil];
            break;
        }
    }
    return YES;
}

@end

@interface PGMPreviewView : NSView
@property (strong) NSDictionary<NSString *, NSNumber *> *values;
@property (strong) NSImage *msgboxImage;
@property (strong) NSImage *ramusImage;
@property (strong) NSImage *handImage;
@property (assign) NSInteger optionCount;
@property (assign) BOOL showHand;
@property (assign) NSInteger textOffset;
@property (assign) BOOL showTitle;
@property (assign) NSInteger activeSection;
@property (strong) NSFont *gameFont;
@end

@implementation PGMPreviewView
- (BOOL)isFlipped { return YES; }
- (void)drawRect:(NSRect)dirty {
    [[NSColor darkGrayColor] setFill];
    NSRectFill(self.bounds);

    CGFloat cw = self.bounds.size.width  - 24;
    CGFloat ch = self.bounds.size.height - 24;
    CGFloat sc = MIN(cw / 480.0, ch / 272.0);
    if (sc <= 0) return;
    CGFloat ox = (self.bounds.size.width  - 480 * sc) / 2;
    CGFloat oy = (self.bounds.size.height - 272 * sc) / 2;

    NSGraphicsContext *ctx = NSGraphicsContext.currentContext;
    [ctx saveGraphicsState];
    NSAffineTransform *t = [NSAffineTransform transform];
    [t translateXBy:ox yBy:oy];
    [t scaleBy:sc];
    [t concat];

    // 背景画布
    [[NSColor colorWithCalibratedRed:0.16 green:0.18 blue:0.26 alpha:1] setFill];
    NSRectFill(NSMakeRect(0, 0, 480, 272));

    int msgDY   = [self.values[@"MSGBOX_DY"] intValue];
    int nameDX  = [self.values[@"DIALOG_NAME_DX"] intValue];
    int nameDY  = [self.values[@"DIALOG_NAME_DY"] intValue];
    int textDX  = [self.values[@"MSGTEXT_DX"] intValue];
    int textDY  = [self.values[@"MSGTEXT_DY"] intValue];
    int lineLen = [self.values[@"MSGTEXT_LINELEN"] intValue];
    int ramDY   = [self.values[@"RAMUS_BUTTON_BG_DY"] intValue];
    int ramStep = [self.values[@"RAMUS_BUTTON_STEP_DY"] intValue];
    int iconDY  = [self.values[@"RAMUS_ICON_DY"] intValue];

    // 对话框：直接画真图，保证和游戏里一模一样
    if (self.msgboxImage) {
        [self.msgboxImage drawInRect:NSMakeRect(0, msgDY, 480, 80)
                            fromRect:NSZeroRect operation:NSCompositingOperationSourceOver
                           fraction:1.0 respectFlipped:YES hints:nil];
    } else {
        NSBezierPath *box = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(0, msgDY, 480, 80)
                                                           xRadius:8 yRadius:8];
        [[NSColor colorWithCalibratedRed:0.85 green:0.84 blue:0.80 alpha:0.95] setFill];
        [box fill];
    }

    // 用游戏自己的字体，字格 16x18
    NSFont *gf = self.gameFont ?: [NSFont systemFontOfSize:15];
    NSMutableParagraphStyle *ps = [NSMutableParagraphStyle new];
    ps.minimumLineHeight = 18;
    ps.maximumLineHeight = 18;
    NSDictionary *attr = @{ NSFontAttributeName: gf,
                            NSForegroundColorAttributeName: NSColor.blackColor,
                            NSParagraphStyleAttributeName: ps };

    // —— 坐标参考线，方便看出起点到底在哪 ——
    [[NSColor colorWithCalibratedRed:1 green:0.35 blue:0.35 alpha:0.85] setStroke];
    NSBezierPath *v = [NSBezierPath bezierPath];
    [v moveToPoint:NSMakePoint(nameDX + 0.5, 0)];
    [v lineToPoint:NSMakePoint(nameDX + 0.5, 272)];
    v.lineWidth = 1; [v stroke];
    NSBezierPath *h = [NSBezierPath bezierPath];
    [h moveToPoint:NSMakePoint(0, nameDY + 0.5)];
    [h lineToPoint:NSMakePoint(480, nameDY + 0.5)];
    h.lineWidth = 1; [h stroke];

    [[NSColor colorWithCalibratedRed:0.2 green:0.9 blue:0.4 alpha:0.85] setStroke];
    NSBezierPath *tv = [NSBezierPath bezierPath];
    [tv moveToPoint:NSMakePoint(textDX + 0.5, msgDY)];
    [tv lineToPoint:NSMakePoint(textDX + 0.5, msgDY + 80)];
    tv.lineWidth = 1; [tv stroke];
    for (int i = 0; i < 3; i++) {
        NSBezierPath *th = [NSBezierPath bezierPath];
        [th moveToPoint:NSMakePoint(0, textDY + i * 18 + 0.5)];
        [th lineToPoint:NSMakePoint(480, textDY + i * 18 + 0.5)];
        th.lineWidth = 1; [th stroke];
    }

    BOOL secDialog = (self.activeSection == 1);
    BOOL secRamus  = (self.activeSection == 2);
    BOOL secTitle  = (self.activeSection == 3);
    BOOL secMenu   = (self.activeSection == 4);

    if (secDialog) {
    // 人名：先画字格边界（红框），再画字
    [[NSColor colorWithCalibratedRed:1 green:0.2 blue:0.2 alpha:0.55] setStroke];
    NSBezierPath *nbox = [NSBezierPath bezierPathWithRect:NSMakeRect(nameDX, nameDY, 32, 18)];
    nbox.lineWidth = 1; [nbox stroke];
    [@"人名" drawInRect:NSMakeRect(nameDX, nameDY + self.textOffset, 32, 18) withAttributes:attr];

    // 正文：字格边界 + 每字 16 宽
    int cols = MIN(lineLen, 24);
    [[NSColor colorWithCalibratedRed:0.2 green:0.9 blue:0.4 alpha:0.35] setStroke];
    for (int i = 0; i < 3; i++) {
        NSBezierPath *rb = [NSBezierPath bezierPathWithRect:
            NSMakeRect(textDX, textDY + i * 18, cols * 16, 18)];
        rb.lineWidth = 1; [rb stroke];
        for (int c = 0; c < cols; c++)
            [@"字" drawInRect:NSMakeRect(textDX + c * 16, textDY + i * 18 + self.textOffset, 16, 18)
               withAttributes:attr];
    }

    }   // secDialog

    // 选项：同样用真图（ramus_bg.png 是上下两帧，58px 一帧）
    NSInteger optN = (secRamus && self.optionCount > 0) ? self.optionCount : 0;
    for (NSInteger i = 0; i < optN; i++) {
        NSRect r = NSMakeRect(0, ramDY + i * ramStep, 480, 58);
        if (r.origin.y + 58 > 272) break;
        if (self.ramusImage) {
            [self.ramusImage drawInRect:r fromRect:NSZeroRect
                              operation:NSCompositingOperationSourceOver
                               fraction:1.0 respectFlipped:YES hints:nil];
        } else {
            NSBezierPath *b = [NSBezierPath bezierPathWithRoundedRect:r xRadius:8 yRadius:8];
            [[NSColor colorWithCalibratedRed:0.72 green:0.74 blue:0.82 alpha:0.85] setFill];
            [b fill];
        }
        [[NSString stringWithFormat:@"选项 %ld", (long)(i + 1)]
            drawAtPoint:NSMakePoint(24, r.origin.y + 20) withAttributes:attr];
    }

    // 标题画面按钮（80x70）
    if (secTitle && self.values[@"TITLE_BUTTON_DX"]) {
        int tdx = [self.values[@"TITLE_BUTTON_DX"] intValue];
        int tdy = [self.values[@"TITLE_BUTTON_DY"] intValue];
        int tstep = [self.values[@"TITLE_BUTTON_STEP_DY"] intValue];
        [[NSColor colorWithCalibratedRed:0.35 green:0.75 blue:0.55 alpha:0.45] setStroke];
        for (int i = 0; i < 2; i++) {
            NSRect r = NSMakeRect(tdx, tdy + i * tstep, 80, 70);
            NSBezierPath *b = [NSBezierPath bezierPathWithRoundedRect:r xRadius:6 yRadius:6];
            b.lineWidth = 1.5; [b stroke];
            [[NSString stringWithFormat:@"%@", i == 0 ? @"start" : @"quit"]
                drawAtPoint:NSMakePoint(r.origin.x + 18, r.origin.y + 28) withAttributes:attr];
        }
    }

    // 菜单按钮（5 个竖排）
    if (secMenu) {
        int mdx = [self.values[@"MENU_BUTTON_DX"] intValue];
        int mdy = [self.values[@"MENU_BUTTON_DY"] intValue];
        int mstep = [self.values[@"MENU_BUTTON_STEP_DY"] intValue];
        [[NSColor colorWithCalibratedRed:0.95 green:0.75 blue:0.35 alpha:0.5] setStroke];
        for (int i = 0; i < 5; i++) {
            NSRect r = NSMakeRect(mdx, mdy + i * mstep, 90, 24);
            NSBezierPath *b = [NSBezierPath bezierPathWithRoundedRect:r xRadius:4 yRadius:4];
            b.lineWidth = 1.2; [b stroke];
        }
    }

    // 手型图标
    if (self.showHand && secRamus) {
        if (self.handImage) {
            [self.handImage drawInRect:NSMakeRect(6, iconDY - 12, 32, 32)
                              fromRect:NSZeroRect operation:NSCompositingOperationSourceOver
                               fraction:1.0 respectFlipped:YES hints:nil];
        } else {
            [[NSColor systemYellowColor] setFill];
            NSRectFill(NSMakeRect(6, iconDY, 16, 16));
        }
    }

    [ctx restoreGraphicsState];

    // 边框和尺寸标注
    NSFrameRect(NSMakeRect(ox, oy, 480 * sc, 272 * sc));
    [[NSColor secondaryLabelColor] set];
    NSDictionary *small = @{ NSFontAttributeName: [NSFont systemFontOfSize:10],
                             NSForegroundColorAttributeName: NSColor.secondaryLabelColor };
    [@"480 × 272（PSP 实际分辨率）" drawAtPoint:NSMakePoint(ox, oy + 272 * sc + 4)
                                withAttributes:small];
}
@end

static NSMenu *PGMCreateMainMenu(void) {
    NSMenu *mb = [NSMenu new];

    NSMenuItem *appItem = [NSMenuItem new];
    [mb addItem:appItem];
    NSMenu *appMenu = [NSMenu new];
    [appMenu addItemWithTitle:@"隐藏 PGM Studio" action:@selector(hide:) keyEquivalent:@"h"];
    [appMenu addItem:[NSMenuItem separatorItem]];
    [appMenu addItemWithTitle:@"退出 PGM Studio" action:@selector(terminate:) keyEquivalent:@"q"];
    appItem.submenu = appMenu;

    // 标准编辑菜单，让编辑器里的 ⌘C/⌘V/⌘Z 正常工作
    NSMenuItem *editItem = [NSMenuItem new];
    [mb addItem:editItem];
    NSMenu *edit = [[NSMenu alloc] initWithTitle:@"编辑"];
    [edit addItemWithTitle:@"撤销" action:@selector(undo:) keyEquivalent:@"z"];
    NSMenuItem *redo = [edit addItemWithTitle:@"重做" action:@selector(redo:) keyEquivalent:@"Z"];
    redo.keyEquivalentModifierMask = NSEventModifierFlagCommand|NSEventModifierFlagShift;
    [edit addItem:[NSMenuItem separatorItem]];
    [edit addItemWithTitle:@"剪切" action:@selector(cut:) keyEquivalent:@"x"];
    [edit addItemWithTitle:@"复制" action:@selector(copy:) keyEquivalent:@"c"];
    [edit addItemWithTitle:@"粘贴" action:@selector(paste:) keyEquivalent:@"v"];
    [edit addItemWithTitle:@"全选" action:@selector(selectAll:) keyEquivalent:@"a"];
    editItem.submenu = edit;

    return mb;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];

        static PGMAppDelegate *delegate = nil;
        delegate = [PGMAppDelegate new];
        NSApp.delegate = delegate;
        NSApp.mainMenu = PGMCreateMainMenu();

        StudioController *c = [StudioController new];
        [c buildUI];
        NSString *proj = nil;
        if (argc > 1) {
            proj = [NSString stringWithUTF8String:argv[1]];
        } else {
            // 双击启动（从 .app 里跑）时，用打进包里的默认工程
            NSFileManager *fm = NSFileManager.defaultManager;
            NSString *last = [NSUserDefaults.standardUserDefaults stringForKey:@"lastProject"];
            BOOL isDir = NO;
            if (last.length && [fm fileExistsAtPath:last isDirectory:&isDir] && isDir) {
                proj = last;                       // 接着上次的工程
            } else {
                NSString *res = NSBundle.mainBundle.resourcePath;
                if (res) {
                    NSString *bundled = [res stringByAppendingPathComponent:@"game"];
                    if ([fm fileExistsAtPath:bundled isDirectory:&isDir] && isDir)
                        proj = bundled;
                }
            }
        }
        if (proj) [c loadProject:proj];

        // 外观固定（截图用，避免不同机器深浅色不一致）
        const char *app = getenv("PGM_STUDIO_APPEARANCE");
        if (app && *app) {
            NSString *name = (strcmp(app, "light") == 0) ? NSAppearanceNameAqua
                                                         : NSAppearanceNameDarkAqua;
            NSAppearance *a = [NSAppearance appearanceNamed:name];
            NSApp.appearance = a;
            c.window.appearance = a;
        }

        // 截图模式：把窗口钉在固定位置，并报出内容区在屏幕上的矩形，
        // 由外部用 screencapture -R 抓真实窗口（PDF 重绘会丢颜色和层背景）
        BOOL hold = getenv("PGM_STUDIO_HOLD") != NULL;
        if (hold || getenv("PGM_STUDIO_FRAME")) {
            NSWindow *w = c.window;
            NSScreen *scr = w.screen ?: NSScreen.mainScreen;
            [w setFrameTopLeftPoint:NSMakePoint(NSMinX(scr.frame) + 80,
                                                NSMaxY(scr.frame) - 120)];
            [w makeKeyAndOrderFront:nil];
            [w displayIfNeeded];
            NSRect cr = [[w contentView] convertRect:[[w contentView] bounds]
                                              toView:nil];
            NSRect srect = [w convertRectToScreen:cr];
            CGFloat H = scr.frame.size.height;
            fprintf(stdout, "FRAME %d %d %d %d\n",
                    (int)NSMinX(w.frame), (int)(H - NSMaxY(w.frame)),
                    (int)w.frame.size.width, (int)w.frame.size.height);
            fprintf(stdout, "CONTENT %d %d %d %d\n",
                    (int)NSMinX(srect), (int)(H - NSMaxY(srect)),
                    (int)srect.size.width, (int)srect.size.height);
            fflush(stdout);
        }

        // 截图模式：PGM_STUDIO_WINSHOT=路径 PGM_STUDIO_TAB=0/1/2
        const char *winshot = getenv("PGM_STUDIO_WINSHOT");
        if (winshot && *winshot) {
            c.shotPath = [NSString stringWithUTF8String:winshot];
            const char *tab = getenv("PGM_STUDIO_TAB");
            [c performSelector:@selector(selectTabIndex:)
                     withObject:@(tab ? atoi(tab) : 0)
                     afterDelay:0.4];
            [c performSelector:@selector(saveWindowImage) withObject:nil afterDelay:1.2];
            [c performSelector:@selector(quitForShot) withObject:nil afterDelay:1.5];
        }
        [NSApp activateIgnoringOtherApps:YES];
        [NSApp run];
    }
    return 0;
}
