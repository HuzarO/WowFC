#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Universal 4x4 mask atlas for TileRenderer's "quad" mode (CHR-RAM games).

CHR-RAM games write their tile graphics into video memory at runtime, so no
per-ROM atlas can be baked. Instead this texture holds every possible 4x4
one-bit mask: cell index m (0..65535) at column m % 256, row m // 256, with
pixel (x, y) of the cell opaque when bit (y * 4 + x) of m is set. A NES tile
is then drawn as 4 quadrants x 3 color values = up to 12 tinted textures.

Contains no game data, only the 65536 bit patterns.

Output: WowFC/QuadMasks.tga (1024 x 1024, 32-bit, white + alpha, bottom-up)
Usage:  python gen_quad_atlas.py
"""

import os
import struct

import numpy as np

SIZE = 1024
CELL = 4


def main():
    m = np.arange(65536, dtype=np.uint32).reshape(256, 256)       # [row, col]
    img = np.zeros((SIZE, SIZE), dtype=np.uint8)                  # alpha, top-down
    for y in range(CELL):
        for x in range(CELL):
            bit = ((m >> (y * CELL + x)) & 1).astype(np.uint8) * 255
            img[y::CELL, x::CELL] = bit
    rgba = np.zeros((SIZE, SIZE, 4), dtype=np.uint8)
    rgba[..., 0:3] = 255
    rgba[..., 3] = img
    bgra = rgba[::-1, :, [2, 1, 0, 3]]                            # bottom-up, BGRA
    out = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "WowFC", "QuadMasks.tga"))
    with open(out, "wb") as f:
        f.write(struct.pack("<BBBHHBHHHHBB", 0, 0, 2, 0, 0, 0, 0, 0, SIZE, SIZE, 32, 0x08))
        f.write(np.ascontiguousarray(bgra).tobytes())
    print("wrote", out)


if __name__ == "__main__":
    main()
