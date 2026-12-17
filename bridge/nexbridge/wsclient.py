"""Minimal RFC 6455 WebSocket client - stdlib only, like the rest of the bridge.

The app's agent relay needs one long-lived connection to the Hermes dashboard's
``/api/ws``; the ``websockets`` package would be the project's first dependency,
so this speaks the wire directly: a handshake plus text frames (masked on the
way out, as RFC 6455 requires of clients). Fragmented messages are reassembled;
ping/pong and close are handled so a chatty gateway cannot wedge the reader.

Usage::

    ws = WSClient("http://127.0.0.1:9119/api/ws",
                  subprotocols=["hermes-gateway-v1"],
                  headers={"Authorization": "Bearer <token>"})
    ws.connect()
    ws.send(json.dumps({...}))
    text = ws.recv(timeout=30)   # str payload of one text message, or None on close
    ws.close()
"""
from __future__ import annotations

import base64
import hashlib
import os
import socket
import ssl
import struct
import time
from urllib.parse import urlsplit

_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
_OP_CONT = 0x0
_OP_TEXT = 0x1
_OP_BIN = 0x2
_OP_CLOSE = 0x8
_OP_PING = 0x9
_OP_PONG = 0xA


class WSError(Exception):
    """Handshake or frame problem - the caller treats it as unreachable."""


class WSClient:
    def __init__(self, url: str, subprotocols=None, headers=None, timeout: float = 10.0):
        self.url = url
        self.subprotocols = list(subprotocols or [])
        self.headers = dict(headers or {})
        self.timeout = timeout
        self.sock: socket.socket | None = None
        self._buf = b""
        self._frag_opcode = None
        self._frag_parts: list[bytes] = []

    # ---------------------------------------------------------------- connect
    def connect(self) -> None:
        parts = urlsplit(self.url)
        tls = parts.scheme in ("https", "wss")
        if parts.scheme not in ("http", "https", "ws", "wss"):
            raise WSError(f"unsupported scheme {parts.scheme!r}")
        host = parts.hostname or ""
        port = parts.port or (443 if tls else 80)
        path = parts.path or "/"
        if parts.query:
            path += "?" + parts.query
        self.sock = socket.create_connection((host, port), timeout=self.timeout)
        if tls:
            self.sock = ssl.create_default_context().wrap_socket(self.sock, server_hostname=host)
        key = base64.b64encode(os.urandom(16)).decode("ascii")
        lines = [
            f"GET {path} HTTP/1.1",
            f"Host: {host}:{port}",
            "Upgrade: websocket",
            "Connection: Upgrade",
            f"Sec-WebSocket-Key: {key}",
            "Sec-WebSocket-Version: 13",
        ]
        if self.subprotocols:
            lines.append("Sec-WebSocket-Protocol: " + ", ".join(self.subprotocols))
        for name, value in self.headers.items():
            lines.append(f"{name}: {value}")
        self.sock.sendall(("\r\n".join(lines) + "\r\n\r\n").encode("ascii"))
        self._read_handshake(key)

    def _read_handshake(self, key: str) -> None:
        sock = self.sock
        assert sock is not None
        sock.settimeout(self.timeout)
        while b"\r\n\r\n" not in self._buf:
            chunk = sock.recv(4096)
            if not chunk:
                raise WSError("connection closed during handshake")
            self._buf += chunk
        head, _, rest = self._buf.partition(b"\r\n\r\n")
        self._buf = rest
        lines = head.decode("latin-1").split("\r\n")
        status = lines[0]
        if " 101 " not in status + " ":
            raise WSError(f"handshake refused: {status}")
        expect = base64.b64encode(
            hashlib.sha1((key + _GUID).encode("ascii")).digest()
        ).decode("ascii")
        for line in lines[1:]:
            name, _, value = line.partition(":")
            if name.strip().lower() == "sec-websocket-accept" and value.strip() != expect:
                raise WSError("bad Sec-WebSocket-Accept")
        sock.settimeout(None)

    # ------------------------------------------------------------------- send
    def send(self, text: str) -> None:
        payload = text.encode("utf-8")
        header = bytearray([0x80 | _OP_TEXT])  # FIN + text
        n = len(payload)
        if n < 126:
            header.append(0x80 | n)
        elif n < (1 << 16):
            header.append(0x80 | 126)
            header += struct.pack(">H", n)
        else:
            header.append(0x80 | 127)
            header += struct.pack(">Q", n)
        mask = os.urandom(4)
        header += mask
        masked = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
        self._send_raw(bytes(header) + masked)

    def _send_raw(self, data: bytes) -> None:
        sock = self.sock
        if sock is None:
            raise WSError("not connected")
        sock.settimeout(self.timeout)
        sock.sendall(data)

    # ------------------------------------------------------------------- recv
    def recv(self, timeout: float | None = None) -> str | None:
        """Return the next full text message, or None when the peer closed."""
        deadline = None if timeout is None else time.monotonic() + timeout
        while True:
            frame = self._read_frame(deadline)
            if frame is None:
                return None
            fin, opcode, payload = frame
            if opcode == _OP_CLOSE:
                self._send_close()
                return None
            if opcode == _OP_PING:
                self._send_raw(_frame(_OP_PONG, payload))
                continue
            if opcode == _OP_PONG:
                continue
            if opcode == _OP_CONT:
                self._frag_parts.append(payload)
            else:
                self._frag_opcode = opcode
                self._frag_parts = [payload]
            if not fin:
                continue
            opcode = self._frag_opcode or _OP_TEXT
            self._frag_opcode = None
            data = b"".join(self._frag_parts)
            self._frag_parts = []
            if opcode == _OP_BIN:
                return data.decode("utf-8", "replace")
            return data.decode("utf-8", "replace")

    def _read_frame(self, deadline: float | None):
        sock = self.sock
        assert sock is not None
        while True:
            if len(self._buf) >= 2:
                b1, b2 = self._buf[0], self._buf[1]
                fin = bool(b1 & 0x80)
                opcode = b1 & 0x0F
                masked = bool(b2 & 0x80)
                n = b2 & 0x7F
                offset = 2
                if n == 126:
                    if len(self._buf) < 4:
                        self._fill(deadline)
                        continue
                    n = struct.unpack(">H", self._buf[2:4])[0]
                    offset = 4
                elif n == 127:
                    if len(self._buf) < 10:
                        self._fill(deadline)
                        continue
                    n = struct.unpack(">Q", self._buf[2:10])[0]
                    offset = 10
                mask = self._buf[offset:offset + 4] if masked else b""
                if len(self._buf) < offset + (4 if masked else 0) + n:
                    self._fill(deadline)
                    continue
                payload = self._buf[offset + (4 if masked else 0):offset + (4 if masked else 0) + n]
                if masked:
                    payload = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
                self._buf = self._buf[offset + (4 if masked else 0) + n:]
                return fin, opcode, payload
            self._fill(deadline)

    def _fill(self, deadline: float | None) -> None:
        sock = self.sock
        assert sock is not None
        if deadline is not None:
            left = deadline - time.monotonic()
            if left <= 0:
                raise TimeoutError("websocket read timed out")
            sock.settimeout(left)
        else:
            sock.settimeout(self.timeout)
        chunk = sock.recv(65536)
        if not chunk:
            self._buf = b""
            raise WSError("connection closed by peer")
        self._buf += chunk

    def _send_close(self) -> None:
        try:
            self._send_raw(_frame(_OP_CLOSE, b""))
        except (OSError, WSError):
            pass

    def close(self) -> None:
        sock, self.sock = self.sock, None
        if sock is None:
            return
        self._send_close()
        try:
            sock.close()
        except OSError:
            pass


def _frame(opcode: int, payload: bytes) -> bytes:
    """One masked client frame (clients must mask)."""
    header = bytearray([0x80 | opcode])
    n = len(payload)
    if n < 126:
        header.append(0x80 | n)
    elif n < (1 << 16):
        header.append(0x80 | 126)
        header += struct.pack(">H", n)
    else:
        header.append(0x80 | 127)
        header += struct.pack(">Q", n)
    mask = os.urandom(4)
    header += mask
    return bytes(header) + bytes(b ^ mask[i % 4] for i, b in enumerate(payload))