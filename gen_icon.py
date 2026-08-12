import zlib, struct, math, os

def write_png(path, size, bg_top, bg_bottom, ring_color=(255,255,255)):
    cx = cy = size/2.0
    R = size*0.34
    thick = max(2, size*0.075)
    # 斜杠端点(对角线, 穿过圆心, 略超出圆环)
    diag = R*0.95
    ax, ay = cx - diag*0.7071, cy - diag*0.7071
    bx, by = cx + diag*0.7071, cy + diag*0.7071
    def dist_to_seg(px,py):
        dx,dy = bx-ax, by-ay
        L2 = dx*dx+dy*dy
        if L2==0: return math.hypot(px-ax,py-ay)
        t = ((px-ax)*dx+(py-ay)*dy)/L2
        t = max(0,min(1,t))
        return math.hypot(px-(ax+t*dx), py-(ay+t*dy))
    radius = size*0.22
    raw = bytearray()
    for y in range(size):
        raw.append(0)  # filter type 0
        for x in range(size):
            # 圆角: 角落外的像素透明。每个角只检查自己所在象限。
            alpha = 255
            corners = [
                (radius, radius, lambda x,y: x<radius and y<radius),   # 左上
                (size-1-radius, radius, lambda x,y: x>size-1-radius and y<radius),  # 右上
                (radius, size-1-radius, lambda x,y: x<radius and y>size-1-radius),  # 左下
                (size-1-radius, size-1-radius, lambda x,y: x>size-1-radius and y>size-1-radius), # 右下
            ]
            for (ccx, ccy, inside) in corners:
                if inside(x,y):
                    d = math.hypot(x-ccx, y-ccy)
                    if d > radius:
                        alpha = 0
            if alpha == 0:
                raw += bytes((0,0,0,0))
                continue
            # 背景渐变
            t = y/(size-1)
            r = int(bg_top[0]+(bg_bottom[0]-bg_top[0])*t)
            g = int(bg_top[1]+(bg_bottom[1]-bg_top[1])*t)
            b = int(bg_top[2]+(bg_bottom[2]-bg_top[2])*t)
            white = False
            d = math.hypot(x-cx, y-cy)
            if abs(d-R) <= thick/2:
                white = True
            if dist_to_seg(x,y) <= thick/2:
                white = True
            if white:
                r,g,b = ring_color
            raw += bytes((r,g,b,255))
    comp = zlib.compress(bytes(raw), 9)
    def chunk(typ, data):
        c = struct.pack(">I", len(data)) + typ + data
        c += struct.pack(">I", zlib.crc32(typ+data) & 0xffffffff)
        return c
    png = b"\x89PNG\r\n\x1a\n"
    png += chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 6, 0, 0, 0))
    png += chunk(b"IDAT", comp)
    png += chunk(b"IEND", b"")
    with open(path,"wb") as f:
        f.write(png)
    print("wrote", path, size, "bytes=", len(png))

out = r"D:\woekbude\trollopen\TrollGestureKiller\layout\Library\PreferenceBundles\TrollGestureKillerPrefs.bundle"
os.makedirs(out, exist_ok=True)
bg_top=(255,149,0); bg_bottom=(255,59,48)  # 橙->红 渐变, 呼应 Troll 主题
# 标准设置入口图标尺寸: @1x=29, @2x=58, @3x=87 (之前 60/120/180 是 2 倍过大, 导致 iOS 按 @1x 自然尺寸溢出显示)
write_png(os.path.join(out,"icon.png"), 29, bg_top, bg_bottom)
write_png(os.path.join(out,"icon@2x.png"), 58, bg_top, bg_bottom)
write_png(os.path.join(out,"icon@3x.png"), 87, bg_top, bg_bottom)
