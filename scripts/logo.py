"""Renders the Tweak logo (site/favicon.svg) to PNGs, with no dependencies.

The logo on a 64x64 grid: a dark rounded tile with two overlapping comment pins,
blue and green, their overlap teal (the palette of the author's other tools).
Run from the repo root: python3 scripts/logo.py
"""
import struct
import zlib

TILE, BLUE, GREEN, TEAL = (0x10, 0x14, 0x1D), (0x4F, 0x6B, 0xED), (0x3F, 0xB9, 0x50), (0x2A, 0x8F, 0x9C)


def in_rrect(x, y, x0, y0, w, h, r):
    if not (x0 <= x <= x0 + w and y0 <= y <= y0 + h):
        return False
    cx = min(max(x, x0 + r), x0 + w - r)
    cy = min(max(y, y0 + r), y0 + h - r)
    return (x - cx) ** 2 + (y - cy) ** 2 <= r * r


def in_pin(x, y, x0, y0):
    """A 38x38 pin: round on three sides, a 5-unit corner bottom left."""
    if not (x0 <= x <= x0 + 38 and y0 <= y <= y0 + 38):
        return False
    lx, ly = x - x0, y - y0
    if lx <= 19 and ly >= 19:  # the squared-off quarter
        if lx < 5 and ly > 33:
            return (lx - 5) ** 2 + (ly - 33) ** 2 <= 25
        return True
    return (lx - 19) ** 2 + (ly - 19) ** 2 <= 361


def color_at(x, y):
    """Colour at a point of the 64-grid, or None outside the tile."""
    if not in_rrect(x, y, 0, 0, 64, 64, 14):
        return None
    # The pins are drawn at 66% around the centre.
    px, py = (x - 32) / 0.66 + 32, (y - 32) / 0.66 + 32
    a, b = in_pin(px, py, 4, 4), in_pin(px, py, 22, 22)
    if a and b:
        return TEAL
    if b:
        return GREEN
    if a:
        return BLUE
    return TILE


def render(size, path, logo=None, background=None, ss=4):
    """size: (w, h). logo: logo edge in px (default the shorter side), centred."""
    w, h = size
    logo = logo or min(w, h)
    ox, oy = (w - logo) / 2, (h - logo) / 2
    rows = []
    for py in range(h):
        row = bytearray(b"\x00")
        for px in range(w):
            acc = [0.0, 0.0, 0.0, 0.0]
            for i in range(ss):
                for j in range(ss):
                    x = (px + (i + 0.5) / ss - ox) * 64 / logo
                    y = (py + (j + 0.5) / ss - oy) * 64 / logo
                    c = color_at(x, y)
                    if c is None and background:
                        c = background
                    if c is not None:
                        acc[0] += c[0]; acc[1] += c[1]; acc[2] += c[2]; acc[3] += 1
            n = acc[3]
            if n:
                row += bytes((round(acc[0] / n), round(acc[1] / n), round(acc[2] / n), round(255 * n / ss**2)))
            else:
                row += b"\x00\x00\x00\x00"
        rows.append(bytes(row))
    chunk = lambda t, d: struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d) & 0xFFFFFFFF)
    data = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0))
    data += chunk(b"IDAT", zlib.compress(b"".join(rows), 9)) + chunk(b"IEND", b"")
    with open(path, "wb") as f:
        f.write(data)


if __name__ == "__main__":
    for s in (16, 32, 48, 128):
        render((s, s), f"extension/icons/{s}.png")
    render((48, 48), "site/favicon.png")
    render((180, 180), "site/apple-touch-icon.png")
    render((1200, 630), "site/og.png", logo=260, background=(0xF7, 0xF7, 0xF5), ss=2)
