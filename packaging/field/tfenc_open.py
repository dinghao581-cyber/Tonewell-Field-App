#!/usr/bin/env python3
"""Open a TFENC v1 independent-key file after authenticating the entire file."""
import argparse
import base64
from datetime import datetime
from getpass import GetPassWarning, getpass
import hashlib
import hmac
import io
import json
from pathlib import Path
import os
import sys
import unicodedata
import warnings

from cryptography.exceptions import InvalidTag
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305
from cryptography.hazmat.primitives.kdf.hkdf import HKDF
from cryptography.hazmat.primitives.kdf.pbkdf2 import PBKDF2HMAC

ROOT = Path(__file__).resolve().parents[2]
WORDS = ROOT / "field/app/Resources/bip39-english.txt"
WORDS_SHA256 = "2f5eed53a4727b4bf8880d8f3f199efc90e58503646d9ff8eff3a2ed3b24dbda"
CHUNK = 65536
RECORD = CHUNK + 16
HEADER_START = b"TFENC\x01\x02"


def load_words(path=WORDS):
    raw = path.read_bytes()
    if hashlib.sha256(raw).hexdigest() != WORDS_SHA256:
        raise ValueError("The BIP-39 English list failed its SHA-256 check")
    words = raw.decode("ascii").splitlines()
    if len(set(words)) != 2048:
        raise ValueError("Invalid BIP-39 English list")
    return words


def mnemonic_to_entropy(mnemonic, words):
    positions = {word: index for index, word in enumerate(words)}
    phrase = mnemonic.lower().split()
    if len(phrase) != 24:
        raise ValueError("Expected 24 words")
    packed = 0
    for word in phrase:
        packed = (packed << 11) | positions[word]
    raw = packed.to_bytes(33, "big")
    entropy, checksum = raw[:32], raw[32:]
    if not hmac.compare_digest(hashlib.sha256(entropy).digest()[:1], checksum):
        raise ValueError("Invalid BIP-39 checksum")
    return entropy


def entropy_to_mnemonic(entropy, words):
    if len(entropy) != 32:
        raise ValueError("Expected 32 entropy bytes")
    packed = int.from_bytes(entropy + hashlib.sha256(entropy).digest()[:1], "big")
    return " ".join(words[(packed >> shift) & 2047] for shift in range(253, -1, -11))


def hkdf(ikm, salt, info):
    return HKDF(algorithm=hashes.SHA256(), length=32, salt=salt, info=info).derive(ikm)


def independent_key(entropy, passphrase, salt, iterations):
    if not 1_000_000 <= iterations <= 4_000_000:
        raise ValueError("Invalid iteration count")
    password = unicodedata.normalize("NFKD", passphrase).encode("utf-8")
    pk = PBKDF2HMAC(algorithm=hashes.SHA256(), length=32, salt=salt, iterations=iterations).derive(password)
    return hkdf(entropy + pk, salt, b"TonewellField v1 independent")


def stream_nonce(index, final):
    return index.to_bytes(11, "big") + bytes([final])


def open_independent(stream, mnemonic, passphrase, words):
    entropy = mnemonic_to_entropy(mnemonic, words)
    prefix = stream.read(76)
    if len(prefix) != 76 or not prefix.startswith(HEADER_START) or prefix[39] != 3:
        raise ValueError("Invalid independent header")
    wrapped = stream.read(60)
    if len(wrapped) != 60:
        raise ValueError("Truncated key wrap")
    kek = independent_key(entropy, passphrase, prefix[40:72], int.from_bytes(prefix[72:76], "big"))
    dek = ChaCha20Poly1305(kek).decrypt(wrapped[:12], wrapped[12:], hashlib.sha256(prefix).digest())
    payload = ChaCha20Poly1305(hkdf(dek, prefix[23:39], b"TonewellField v1 payload"))
    record = stream.read(RECORD)
    index = 0
    image = bytearray()
    while True:
        if len(record) != RECORD:
            raise ValueError("Invalid record length")
        after = stream.read(RECORD)
        final = not after
        chunk = payload.decrypt(stream_nonce(index, final), record, None)
        if index == 0:
            length = int.from_bytes(chunk[:4], "big")
            if not 1 <= length <= 4096:
                raise ValueError("Invalid JSON length")
            metadata = json.loads(chunk[4:4 + length].decode("utf-8"))
            dimensions = (metadata["width"], metadata["height"], metadata["imageBytes"])
            padding = metadata["paddingBytes"]
            utc = metadata["utc"]
            if (type(metadata["version"]) is not int or metadata["version"] != 1
                    or metadata["type"] not in ("jpeg", "heic")
                    or not all(type(value) is int and value > 0 for value in dimensions)
                    or len(padding) != 5 or not padding.isascii() or not padding.isdecimal() or int(padding) >= CHUNK
                    or not utc.endswith("Z")):
                raise ValueError("Invalid metadata")
            datetime.fromisoformat(utc[:-1] + "+00:00")
            chunk = chunk[4 + length:]
        remaining = metadata["imageBytes"] - len(image)
        image.extend(chunk[:remaining])
        if final:
            tail = chunk[remaining:]
            if len(image) != metadata["imageBytes"] or len(tail) != int(padding) or any(tail):
                raise ValueError("Invalid plaintext lengths or padding")
            return metadata, image
        if len(image) >= metadata["imageBytes"]:
            raise ValueError("Image ended before final record")
        index += 1
        record = after


def vector():
    entropy = bytes(range(0x00, 0x20))
    passphrase = "Café Ångström"
    salt = bytes(range(0x20, 0x40))
    dek = bytes(range(0x40, 0x60))
    batch = bytes(range(0x60, 0x70))
    file_nonce = bytes(range(0x70, 0x80))
    wrap_nonce = bytes(range(0x80, 0x8c))
    iterations = 1_000_000
    image = bytes(range(256)) * 512
    metadata = {
        "version": 1, "utc": "2026-11-29T00:00:00Z", "width": 512, "height": 256,
        "type": "jpeg", "imageBytes": len(image), "paddingBytes": "00000",
    }
    encode = lambda: json.dumps(metadata, sort_keys=True, separators=(",", ":")).encode("utf-8")
    metadata["paddingBytes"] = f"{(-(4 + len(encode()) + len(image))) % CHUNK:05d}"
    body = encode()
    plain = len(body).to_bytes(4, "big") + body + image + bytes(int(metadata["paddingBytes"]))
    assert len(plain) == 3 * CHUNK
    prefix = HEADER_START + batch + file_nonce + b"\x03" + salt + iterations.to_bytes(4, "big")
    kek = independent_key(entropy, passphrase, salt, iterations)
    result = prefix + wrap_nonce + ChaCha20Poly1305(kek).encrypt(wrap_nonce, dek, hashlib.sha256(prefix).digest())
    payload = ChaCha20Poly1305(hkdf(dek, file_nonce, b"TonewellField v1 payload"))
    for i in range(3):
        result += payload.encrypt(stream_nonce(i, i == 2), plain[i * CHUNK:(i + 1) * CHUNK], None)
    return result, entropy, passphrase, image


def check_vectors(words):
    format_doc = (ROOT / "docs/field/FORMAT.md").read_text(encoding="utf-8")
    encoded = format_doc.split("<!-- TFENC-V1-VECTOR -->\n```base64\n", 1)[1].split("\n```", 1)[0]
    expected = base64.b64decode("".join(encoded.split()), validate=True)
    result, entropy, passphrase, image = vector()
    if result != expected:
        raise ValueError("TFENC byte vector differs from FORMAT.md")
    _, recovered = open_independent(io.BytesIO(expected), entropy_to_mnemonic(entropy, words), passphrase, words)
    if recovered != image:
        raise ValueError("TFENC vector image differs")
    vectors = json.loads((ROOT / "packaging/field/bip39-256-vectors.json").read_text(encoding="utf-8"))
    if len(vectors) != 8:
        raise ValueError("Expected all eight official English 256-bit vectors")
    for hex_entropy, mnemonic in vectors:
        entropy = bytes.fromhex(hex_entropy)
        if entropy_to_mnemonic(entropy, words) != mnemonic or mnemonic_to_entropy(mnemonic, words) != entropy:
            raise ValueError("BIP-39 official vector differs")
    print(f"PASS Python TFENC exact bytes ({len(result)}) and all {len(vectors)} BIP-39 vectors")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("file", type=Path, nargs="?")
    parser.add_argument("output", type=Path, nargs="?", help="new file to write the authenticated JPEG or HEIC")
    parser.add_argument("--word-list", type=Path, default=WORDS)
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()
    words = load_words(args.word_list)
    if args.self_test:
        check_vectors(words)
        return 0
    if args.file is None or args.output is None:
        parser.error("provide an input and an output, or use --self-test")
    if not sys.stdin.isatty():
        parser.error("run in a terminal for hidden credential input")
    try:
        with warnings.catch_warnings():
            warnings.simplefilter("error", GetPassWarning)
            mnemonic = getpass("24 words (in order): ")
            passphrase = getpass("Passphrase: ")
    except (EOFError, GetPassWarning):
        parser.error("secure terminal input is unavailable")
    try:
        with args.file.open("rb") as stream:
            metadata, image = open_independent(stream, mnemonic, passphrase, words)
    except (InvalidTag, ValueError, TypeError, KeyError, OverflowError, OSError):
        print("Cannot open: words, passphrase or file do not match", file=sys.stderr)
        return 1
    # The whole file is authenticated before anything is written. Write owner-only, never over an existing file,
    # and remove the output again if writing fails part-way.
    try:
        descriptor = os.open(args.output, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    except OSError as error:
        print(f"Cannot write output: {error.strerror}", file=sys.stderr)
        return 1
    try:
        with os.fdopen(descriptor, "wb") as output:
            output.write(image)
            output.flush()
            os.fsync(output.fileno())
    except OSError as error:
        try:
            os.unlink(args.output)
        except OSError:
            pass
        print(f"Cannot write output: {error.strerror}", file=sys.stderr)
        return 1
    print(f"Opened. Authenticated export time (UTC): {metadata['utc']}, {metadata['type']}, "
          f"{metadata['width']}x{metadata['height']}", file=sys.stderr)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
