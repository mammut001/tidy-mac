#!/usr/bin/env python3
"""scripts/ed25519_verify.py 的单元测试（含 RFC 8032 7.1 官方测试向量）。"""
import base64
import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import ed25519_verify as ed  # noqa: E402

# RFC 8032 Section 7.1 Test Vectors
TEST_VECTORS = [
    (
        "RFC8032-TEST1-empty",
        "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a",
        "",
        "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e06522490155"
        "5fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b",
    ),
    (
        "RFC8032-TEST2-one-byte",
        "3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c",
        "72",
        "92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da"
        "085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00",
    ),
    (
        "RFC8032-TEST3-two-bytes",
        "fc51cd8e6218a1a38da47ed00230f0580816ed13ba3303ac5deb911548908025",
        "af82",
        "6291d657deec24024827e69c3abe01a30ce548a284743a445e3680d7db5ac3ac"
        "18ff9b538d16f290ae67f760984dc6594a7c15e9716ed28dc027beceea1ec40a",
    ),
]


class Ed25519VerifyTests(unittest.TestCase):
    def test_rfc8032_vectors_pass(self):
        for name, pub_hex, msg_hex, sig_hex in TEST_VECTORS:
            with self.subTest(name=name):
                self.assertTrue(
                    ed.verify_bytes(
                        bytes.fromhex(pub_hex),
                        bytes.fromhex(sig_hex),
                        bytes.fromhex(msg_hex),
                    )
                )

    def test_tampered_message_fails(self):
        _, pub_hex, msg_hex, sig_hex = TEST_VECTORS[2]
        tampered = bytearray(bytes.fromhex(msg_hex))
        tampered[0] ^= 0x01
        self.assertFalse(ed.verify_bytes(bytes.fromhex(pub_hex), bytes.fromhex(sig_hex), bytes(tampered)))

    def test_tampered_signature_fails(self):
        _, pub_hex, msg_hex, sig_hex = TEST_VECTORS[1]
        tampered = bytearray(bytes.fromhex(sig_hex))
        tampered[-1] ^= 0x01
        self.assertFalse(ed.verify_bytes(bytes.fromhex(pub_hex), bytes(tampered), bytes.fromhex(msg_hex)))

    def test_wrong_public_key_fails(self):
        _, _, msg_hex, sig_hex = TEST_VECTORS[1]
        other_pub_hex = TEST_VECTORS[0][1]
        self.assertFalse(ed.verify_bytes(bytes.fromhex(other_pub_hex), bytes.fromhex(sig_hex), bytes.fromhex(msg_hex)))

    def test_non_canonical_s_ge_l_fails(self):
        _, pub_hex, msg_hex, sig_hex = TEST_VECTORS[0]
        sig = bytearray(bytes.fromhex(sig_hex))
        s = int.from_bytes(sig[32:], "little")
        sig[32:] = (s + ed._L).to_bytes(32, "little")
        self.assertFalse(ed.verify_bytes(bytes.fromhex(pub_hex), bytes(sig), bytes.fromhex(msg_hex)))

    def test_wrong_lengths_rejected(self):
        self.assertFalse(ed.verify_bytes(b"\x00" * 31, b"\x00" * 64, b""))
        self.assertFalse(ed.verify_bytes(b"\x00" * 32, b"\x00" * 63, b""))

    def test_cli_verify_file(self):
        _, pub_hex, msg_hex, sig_hex = TEST_VECTORS[2]
        pub_b64 = base64.b64encode(bytes.fromhex(pub_hex)).decode("ascii")
        sig_b64 = base64.b64encode(bytes.fromhex(sig_hex)).decode("ascii")
        with tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, "payload.bin")
            with open(path, "wb") as f:
                f.write(bytes.fromhex(msg_hex))
            self.assertEqual(
                ed.main(["--public-key-b64", pub_b64, "--signature-b64", sig_b64, "--file", path]),
                0,
            )
            with open(path, "wb") as f:
                f.write(b"\xaf\x83")
            self.assertEqual(
                ed.main(["--public-key-b64", pub_b64, "--signature-b64", sig_b64, "--file", path]),
                1,
            )


if __name__ == "__main__":
    unittest.main()
