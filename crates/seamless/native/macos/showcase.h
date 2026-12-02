// Local sample document used only by the screen-capture acceptance fixture.
static NSColor *inkColor(CGFloat r, CGFloat g, CGFloat b) {
    return [NSColor colorWithSRGBRed:r/255 green:g/255 blue:b/255 alpha:1];
}
static void label(NSView *v, NSString *s, CGFloat x, CGFloat y, CGFloat w, CGFloat h,
                  CGFloat size, NSFontWeight weight, NSColor *color) {
    NSTextField *f = [NSTextField labelWithString:s];
    f.frame=NSMakeRect(x,y,w,h); f.font=[NSFont systemFontOfSize:size weight:weight];
    f.textColor=color; [v addSubview:f];
}
static void swatch(NSView *v, CGFloat x, CGFloat y, CGFloat w, CGFloat h, NSColor *c, CGFloat radius) {
    NSView *box=[[NSView alloc] initWithFrame:NSMakeRect(x,y,w,h)];
    box.wantsLayer=YES;box.layer.backgroundColor=c.CGColor;box.layer.cornerRadius=radius;[v addSubview:box];
}
static void showSampleDocument(NSWindow *window) {
    NSView *v=window.contentView;
    NSColor *ink=inkColor(34,40,43), *quiet=inkColor(90,99,102), *jade=inkColor(32,106,89);
    window.backgroundColor=inkColor(250,249,246);
    label(v,@"STUDIO  /  FIELD NOTES",32,319,440,20,12,NSFontWeightSemibold,jade);
    label(v,@"城市色彩采样",29,258,530,52,39,NSFontWeightSemibold,ink);
    label(v,@"周四的拍摄笔记",32,230,490,24,16,NSFontWeightRegular,quiet);
    NSArray<NSColor*> *pal=@[inkColor(46,75,80),inkColor(72,115,111),inkColor(174,188,165),inkColor(219,181,143),inkColor(183,113,87)];
    for(NSUInteger i=0;i<pal.count;i++)swatch(v,32+i*103,135,99,72,pal[i],6);
    label(v,@"取景安排",32,87,300,26,18,NSFontWeightSemibold,ink);
    label(v,@"上午沿河拍摄树影与桥墩，傍晚补录老街门面。",32,53,514,25,15,NSFontWeightRegular,quiet);
    label(v,@"笔记  04",32,17,200,20,12,NSFontWeightRegular,jade);
}
