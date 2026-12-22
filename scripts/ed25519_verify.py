#!/usr/bin/env python3
"""纯标准库 RFC 8032 Ed25519 验签（不依赖钥匙串或第三方库）。

用途：
  - make-release.sh 在签完名后，独立于钥匙串，用包内 Info.plist 的 SUPublicEDKey 复核 zip 签名。
  - publish-release.sh 在发布前和发布后，用 config/sparkle-public-ed-key.txt 复核本地和线上 zip。

用法：
  python3 scripts/ed25519_verify.py --public-key-b64 <KEY> --signature-b64 <SIG> --file <PATH>
"""
from __future__ import annotations

import argparse
import base64
import binascii
import hashlib
import sys
from typing import Optional

# RFC 8032 Section 5.1 参数
_P = 2**255 - 19
_L = 2**252 + 27742317777372353535851937790883648493
_D = (-121665 * pow(121666, -1, _P)) % _P
_I = pow(2, (_P - 1) // 4, _P)


def _recover_x(y: int, sign: int) -> Optional[int]:
    if y >= _P:
        return None
    x2 = (y * y - 1) * pow(_D * y * y + 1, -1, _P) % _P
    if x2 == 0:
        return None if sign else 0
    x = pow(x2, (_P + 3) // 8, _P)
    if (x * x - x2) % _P != 0:
        x = (x * _I) % _P
    if (x * x - x2) % _P != 0:
        return None
    if (x & 1) != sign:
        x = _P - x
    return x


_BY = (4 * pow(5, -1, _P)) % _P
_BX = _recover_x(_BY, 0)
assert _BX is not None
_BASE = (_BX, _BY, 1, (_BX * _BY) % _P)
_NEUTRAL = (0, 1, 1, 0)


def _point_add(
    p1: tuple[int, int, int, int],
    p2: tuple[int, int, int, int],
) -> tuple[int, int, int, int]:
    x1, y1, z1, t1 = p1
    x2, y2, z2, t2 = p2
    a = ((y1 - x1) * (y2 - x2)) % _P
    b = ((y1 + x1) * (y2 + x2)) % _P
    c = (2 * _D * t1 * t2) % _P
    d = (2 * z1 * z2) % _P
    e = (b - a) % _P
    f = (d - c) % _P
    g = (d + c) % _P
    h = (b + a) % _P
    return ((e * f) % _P, (g * h) % _P, (f * g) % _P, (e * h) % _P)


def _point_mul(s: int, p: tuple[int, int, int, int]) -> tuple[int, int, int, int]:
    q = _NEUTRAL
    cur = p
    while s > 0:
        if s & 1:
            q = _point_add(q, cur)
        cur = _point_add(cur, cur)
        s >>= 1
    return q


def _point_equal(
    p1: tuple[int, int, int, int],
    p2: tuple[int, int, int, int],
) -> bool:
    x1, y1, z1, _ = p1
    x2, y2, z2, _ = p2
    return (x1 * z2 - x2 * z1) % _P == 0 and (y1 * z2 - y2 * z1) % _P == 0


def _decode_point(data: bytes) -> Optional[tuple[int, int, int, int]]:
    if len(data) != 32:
        return None
    y = int.from_bytes(data, "little")
    sign = y >> 255
    y &= (1 << 255) - 1
    x = _recover_x(y, sign)
    if x is None:
        return None
    return (x, y, 1, (x * y) % _P)


def decode_b64_exact(raw: str, expected_len: int, label: str) -> bytes:
    cleaned = "".join(raw.split())
    try:
        decoded = base64.b64decode(cleaned, validate=True)
    except (binascii.Error, ValueError) as exc:
        raise ValueError(f"{label} 不是合法的 base64：{exc}") from exc
    if len(decoded) != expected_len:
        raise ValueError(f"{label} 解码后应为 {expected_len} 字节，实际 {len(decoded)} 字节")
    return decoded


def verify_bytes(public_key: bytes, signature: bytes, message: bytes) -> bool:
    """按 RFC 8032 Section 5.1.7 校验 Ed25519 签名（严格拒绝非规范编码与 S >= L）。"""
    if len(public_key) != 32 or len(signature) != 64:
        return False
    r_bytes = signature[:32]
    s_int = int.from_bytes(signature[32:], "little")
    if s_int >= _L:
        return False
    a_point = _decode_point(public_key)
    r_point = _decode_point(r_bytes)
    if a_point is None or r_point is None:
        return False
    h = int.from_bytes(hashlib.sha512(r_bytes + public_key + message).digest(), "little") % _L
    lhs = _point_mul(s_int, _BASE)
    rhs = _point_add(r_point, _point_mul(h, a_point))
    return _point_equal(lhs, rhs)


def verify_file(public_key_b64: str, signature_b64: str, file_path: str) -> bool:
    pub = decode_b64_exact(public_key_b64, 32, "公钥")
    sig = decode_b64_exact(signature_b64, 64, "签名")
    with open(file_path, "rb") as f:
        data = f.read()
    return verify_bytes(pub, sig, data)


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description="RFC 8032 Ed25519 独立验签工具")
    parser.add_argument("--public-key-b64", required=True, help="32 字节 Ed25519 公钥的 base64")
    parser.add_argument("--signature-b64", required=True, help="64 字节 Ed25519 签名的 base64")
    parser.add_argument("--file", required=True, help="要校验的文件路径")
    args = parser.parse_args(argv)
    try:
        ok = verify_file(args.public_key_b64, args.signature_b64, args.file)
    except (OSError, ValueError) as exc:
        print(f"ed25519 verify failed: {exc}", file=sys.stderr)
        return 1
    if not ok:
        print("ed25519 verify failed: 签名与公钥/文件内容不匹配", file=sys.stderr)
        return 1
    print("ed25519 verify ok")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
