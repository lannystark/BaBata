#!/usr/bin/env python3
"""生成 BaBaTa Launcher 的 icns 图标"""
import struct
import zlib
import os

WIDTH, HEIGHT = 512, 512

def make_icon_data():
    """生成一个紫色渐变 + 星星图标的 RGBA 像素数据"""
    pixels = bytearray(WIDTH * HEIGHT * 4)
    cx, cy = WIDTH // 2, HEIGHT // 2
    r_max = WIDTH // 2 - 20

    for y in range(HEIGHT):
        for x in range(WIDTH):
            dx = x - cx
            dy = y - cy
            dist = (dx * dx + dy * dy) ** 0.5
            idx = (y * WIDTH + x) * 4

            if dist > r_max:
                # 圆外透明
                pixels[idx] = 0
                pixels[idx + 1] = 0
                pixels[idx + 2] = 0
                pixels[idx + 3] = 0
            else:
                # 紫色渐变
                t = dist / r_max
                r = int(100 + 60 * (1 - t))   # 100→160
                g = int(60 + 30 * (1 - t))     # 60→90
                b = int(220 + 35 * (1 - t))    # 220→255

                # 画五角星
                angle = __import__('math').atan2(dy, dx)
                star_r = r_max * 0.55
                star_angle = angle + __import__('math').pi / 2
                # 五角星内外半径交替
                point_angle = star_angle % (2 * __import__('math').pi / 5)
                in_point = point_angle > __import__('math').pi / 5
                if in_point:
                    star_boundary = star_r * 0.38
                else:
                    star_boundary = star_r

                if dist <= star_boundary:
                    # 星星内部：亮白紫
                    r = min(255, r + 100)
                    g = min(255, g + 100)
                    b = min(255, b + 30)

                pixels[idx] = r
                pixels[idx + 1] = g
                pixels[idx + 2] = b
                pixels[idx + 3] = 255

    return bytes(pixels)

def make_icns(output_path):
    """生成 .icns 文件（包含 512x512 和 256x256）"""
    icon_data = make_icon_data()

    # 512x512 RGBA
    icon_512 = icon_data
    icon_256 = bytearray()
    for y in range(0, HEIGHT, 2):
        for x in range(0, WIDTH, 2):
            idx = (y * WIDTH + x) * 4
            icon_256.extend(icon_data[idx:idx + 4])

    # PNG 格式更可靠，用 PNG 制作各尺寸
    try:
        from PIL import Image
        from io import BytesIO
        has_pil = True
    except ImportError:
        has_pil = False

    if has_pil:
        img = Image.frombytes('RGBA', (WIDTH, HEIGHT), icon_data)
        # 生成各尺寸
        sizes_data = []
        for sz, tag in [(16, b'icp4'), (32, b'icp5'), (64, b'icp6'),
                        (128, b'ic07'), (256, b'ic08'), (512, b'ic09')]:
            resized = img.resize((sz, sz), Image.LANCZOS)
            buf = BytesIO()
            resized.save(buf, 'PNG')
            sizes_data.append((tag, buf.getvalue()))

        entries = bytearray()
        for tag, data in sizes_data:
            entry_size = 8 + len(data)
            entries.extend(tag)
            entries.extend(struct.pack('>I', entry_size))
            entries.extend(data)

        total_size = 4 + 4 + len(entries)
        icns = bytearray()
        icns.extend(b'icns')
        icns.extend(struct.pack('>I', total_size))
        icns.extend(entries)
    else:
        # 无 PIL，用 ARGB 格式
        # ic07 = 512x512 ARGB
        argb_512 = bytearray()
        for i in range(0, len(icon_512), 4):
            argb_512.append(icon_512[i + 3])  # A
            argb_512.append(icon_512[i])      # R
            argb_512.append(icon_512[i + 1])  # G
            argb_512.append(icon_512[i + 2])  # B

        entries = bytearray()
        tag = b'ic07'
        entry_size = 8 + len(argb_512)
        entries.extend(tag)
        entries.extend(struct.pack('>I', entry_size))
        entries.extend(argb_512)

        total_size = 4 + 4 + len(entries)
        icns = bytearray()
        icns.extend(b'icns')
        icns.extend(struct.pack('>I', total_size))
        icns.extend(entries)

    with open(output_path, 'wb') as f:
        f.write(icns)
    print(f"Written {len(icns)} bytes to {output_path}")

if __name__ == '__main__':
    output = os.path.expanduser('~/Projects/BaBaTaLauncher/BaBaTaLauncher.app/Contents/Resources/AppIcon.icns')
    make_icns(output)
