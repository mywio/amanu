from __future__ import annotations

import errno
import fcntl
import hashlib
import json
import os
from pathlib import Path
import socket
import stat
import struct

from PySide6.QtCore import QObject, QTimer, Signal
from PySide6.QtNetwork import QLocalServer


ACTIONS = frozenset(("settings", "toggle", "start", "stop", "cancel", "press", "release"))
MAX_MESSAGE = 1024


def socket_path() -> Path:
    runtime = os.environ.get("XDG_RUNTIME_DIR")
    directory = Path(runtime) / "amanu-dictation" if runtime else Path.home() / ".amanu-ipc"
    wayland = os.environ.get("WAYLAND_DISPLAY")
    session = f"wayland:{wayland}" if wayland else "x11:" + os.environ.get("DISPLAY", "")
    digest = hashlib.sha256(session.encode()).hexdigest()[:16]
    filename = f"control-{digest}.sock"
    # Linux sockaddr_un has a short pathname limit. A long custom runtime
    # directory still gets an owned, private filesystem socket, never an
    # abstract socket whose permissions would be ignored.
    if len(os.fsencode(directory / filename)) >= 100:
        directory = Path.home() / ".amanu-ipc"
        if len(os.fsencode(directory / filename)) >= 100:
            raise OSError("Set XDG_RUNTIME_DIR to a shorter private directory for dictation.")
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    info = directory.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) & 0o077:
        raise PermissionError("The dictation control directory must belong to you and have mode 0700.")
    return directory / filename


def decode_command(message: bytes) -> str:
    if len(message) > MAX_MESSAGE:
        raise ValueError("The control message is too large.")
    value = json.loads(message)
    if not isinstance(value, dict) or set(value) != {"action"} or not isinstance(value["action"], str) or value["action"] not in ACTIONS:
        raise ValueError("Only dictation control actions are accepted.")
    return value["action"]


def send_command(action: str, *, path: Path | None = None, timeout: float = 1.0) -> bool:
    if action not in ACTIONS:
        raise ValueError("Unknown dictation command.")
    path = path or socket_path()
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
        client.settimeout(timeout)
        try:
            client.connect(str(path))
        except OSError as error:
            if error.errno in (errno.ENOENT, errno.ECONNREFUSED):
                return False
            raise
        credentials = client.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, struct.calcsize("iII"))
        _, user, _ = struct.unpack("iII", credentials)
        if user != os.getuid():
            raise PermissionError("The dictation process belongs to another user.")
        client.sendall(json.dumps({"action": action}).encode() + b"\n")
        response = client.recv(32)
        if response.strip() != b"ok":
            raise RuntimeError("The dictation app did not accept the command.")
    return True


class CommandServer(QObject):
    command = Signal(str)

    def __init__(self, *, path: Path | None = None, parent=None):
        super().__init__(parent)
        self.path = path or socket_path()
        self.server = QLocalServer(self)
        self.server.setSocketOptions(QLocalServer.SocketOption.UserAccessOption)
        self.server.newConnection.connect(self._accept)
        self.lock = None
        self.clients = set()

    def start(self):
        descriptor = os.open(str(self.path) + ".lock", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
        try:
            fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            os.close(descriptor)
            raise RuntimeError("A dictation app is already starting in this desktop session.") from None
        self.lock = descriptor
        if self.path.exists() or self.path.is_symlink():
            info = self.path.lstat()
            if not stat.S_ISSOCK(info.st_mode) or info.st_uid != os.getuid():
                self.close()
                raise PermissionError("The dictation control socket has an unexpected owner or type.")
            # Holding the session lock excludes another live instance. Only its
            # stale socket can remain after an interrupted process.
            QLocalServer.removeServer(str(self.path))
        if not self.server.listen(str(self.path)):
            message = self.server.errorString()
            self.close()
            raise RuntimeError(f"Cannot start dictation control: {message}")

    def _accept(self):
        while self.server.hasPendingConnections():
            client = self.server.nextPendingConnection()
            try:
                duplicate = socket.fromfd(client.socketDescriptor(), socket.AF_UNIX, socket.SOCK_STREAM)
                try:
                    credentials = duplicate.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, struct.calcsize("iII"))
                    _, user, _ = struct.unpack("iII", credentials)
                finally:
                    duplicate.close()
                if user != os.getuid():
                    raise PermissionError("Different user")
            except Exception:
                client.abort()
                client.deleteLater()
                continue
            self.clients.add(client)
            client.setReadBufferSize(MAX_MESSAGE + 1)
            buffer = bytearray()
            timeout = QTimer(client)
            timeout.setSingleShot(True)
            timeout.setInterval(2000)
            timeout.timeout.connect(client.abort)
            timeout.start()

            def read(client=client, buffer=buffer):
                buffer.extend(bytes(client.readAll()))
                if len(buffer) > MAX_MESSAGE:
                    client.abort()
                    return
                if b"\n" not in buffer:
                    return
                try:
                    action = decode_command(bytes(buffer))
                except (ValueError, TypeError, UnicodeError):
                    client.abort()
                    return
                client.write(b"ok\n")
                client.flush()
                client.disconnectFromServer()
                self.command.emit(action)

            def finished(client=client):
                self.clients.discard(client)
                client.deleteLater()

            client.readyRead.connect(read)
            client.disconnected.connect(finished)
            if client.bytesAvailable():
                read()

    def close(self):
        for client in tuple(self.clients):
            client.abort()
        self.server.close()
        if self.lock is not None:
            fcntl.flock(self.lock, fcntl.LOCK_UN)
            os.close(self.lock)
            self.lock = None
