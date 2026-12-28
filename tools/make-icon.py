#!/usr/bin/env python3
"""Generate the original BalatroBanana Store/tile icon (256x256 pixel art).

All artwork is drawn programmatically here (simple geometric shapes on a
64x64 grid, upscaled 4x): a banana mascot on a deep-teal field. No Balatro
artwork, characters, logos, or fonts are used, so the icon is freely
distributable. Re-run to regenerate: python3 tools/make-icon.py
"""
import os
from PIL import Image, ImageDraw

S = 64            # grid
SCALE = 4         # -> 256x256
OUT = os.path.join(os.path.dirname(__file__), "..", "assets", "balatrobanana-icon.png")

BG = (23, 58, 74)          # deep teal
BG_DARK = (15, 40, 52)
OUTLINE = (46, 32, 12)
BANANA = (250, 205, 64)
BANANA_D = (232, 176, 32)
CREAM = (255, 240, 190)
BROWN = (122, 82, 42)
DARK = (38, 30, 18)
BLUSH = (244, 140, 110)
WHITE = (255, 255, 255)

im = Image.new("RGB", (S, S), BG)
d = ImageDraw.Draw(im)

# subtle checkerboard-free vignette corners
d.rectangle([0, 0, S - 1, 3], fill=BG_DARK)
d.rectangle([0, S - 4, S - 1, S - 1], fill=BG_DARK)

# banana body: big ellipse minus offset ellipse -> crescent opening up-right
body = [4, 12, 60, 60]
cut = [17, 4, 63, 48]
d.ellipse([body[0] - 1, body[1] - 1, body[2] + 1, body[3] + 1], fill=OUTLINE)
d.ellipse(body, fill=BANANA)
d.ellipse(cut, fill=BG)
# inner shading crescent (drawn before cut is overwritten lightly)
d.arc([10, 18, 56, 58], start=95, end=205, fill=BANANA_D, width=2)
d.arc([12, 22, 52, 58], start=100, end=190, fill=CREAM, width=1)

# peel ridge lines
for off in (0, 3):
    d.arc([8 + off, 16 + off, 58 - off, 58 - off], start=110, end=195, fill=BANANA_D, width=1)

# stem at top tip
d.polygon([(8, 14), (12, 10), (15, 13), (11, 18)], fill=BROWN, outline=OUTLINE)

# face on the lower-left body
d.ellipse([17, 38, 21, 44], fill=DARK)     # left eye
d.ellipse([31, 40, 35, 46], fill=DARK)     # right eye
d.arc([19, 43, 33, 52], start=15, end=165, fill=DARK, width=2)  # smile
d.ellipse([13, 45, 19, 49], fill=BLUSH)    # blush L
d.ellipse([36, 47, 42, 51], fill=BLUSH)    # blush R

# sparkle stars (original decoration)
def sparkle(cx, cy, r, col):
    d.polygon([(cx, cy - r), (cx + 1, cy - 1), (cx + r, cy), (cx + 1, cy + 1),
               (cx, cy + r), (cx - 1, cy + 1), (cx - r, cy), (cx - 1, cy - 1)], fill=col)

sparkle(53, 9, 4, WHITE)
sparkle(57, 22, 2, BANANA)
sparkle(58, 34, 2, WHITE)

im = im.resize((S * SCALE, S * SCALE), Image.NEAREST)
os.makedirs(os.path.dirname(os.path.abspath(OUT)), exist_ok=True)
im.save(OUT)
print("wrote", os.path.abspath(OUT), im.size)
