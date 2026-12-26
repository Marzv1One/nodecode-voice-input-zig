#!/usr/bin/env python3
"""Local-only integration test; no OpenRouter credentials or network needed."""

import base64
import hashlib
import json
import os
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import threading

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"


def read_exact(conn, length):
    data = bytearray()
    while len(data) < length:
        chunk = conn.recv(length - len(data))
        if not chunk:
            raise EOFError("unexpected EOF from client")
        data.extend(chunk)
    return bytes(data)


def read_frame(conn):
    first, second = read_exact(conn, 2)
    fin = bool(first & 0x80)
    opcode = first & 0x0F
    masked = bool(second & 0x80)
    length = second & 0x7F
    if length == 126:
        length = struct.unpack("!H", read_exact(conn, 2))[0]
    elif length == 127:
        length = struct.unpack("!Q", read_exact(conn, 8))[0]
    mask = read_exact(conn, 4) if masked else None
    payload = read_exact(conn, length)
    if mask:
        payload = bytes(byte ^ mask[index % 4] for index, byte in enumerate(payload))
    return fin, opcode, payload


def send_frame(conn, opcode, payload=b"", fin=True):
    first = (0x80 if fin else 0) | opcode
    length = len(payload)
    if length <= 125:
        header = struct.pack("!BB", first, length)
    elif length <= 65535:
        header = struct.pack("!BBH", first, 126, length)
    else:
        header = struct.pack("!BBQ", first, 127, length)
    conn.sendall(header + payload)


def send_json(conn, value):
    send_frame(conn, 1, json.dumps(value, separators=(",", ":")).encode())


class MockServer:
    def __init__(self, binary=False, close_during_handshake=False,
                 resume_after=None, early_done=False):
        self.binary = binary
        self.close_during_handshake = close_during_handshake
        self.audio = bytearray()
        self.resume_after = resume_after
        self.early_done = early_done
        self.ended = False
        self.update = None
        self.error = None
        self.audio_started = threading.Event()
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(1)
        self.port = self.sock.getsockname()[1]
        self.thread = threading.Thread(target=self.run, daemon=True)

    def start(self):
        self.thread.start()

    def run(self):
        conn = None
        try:
            conn, _ = self.sock.accept()
            conn.settimeout(15)
            request = bytearray()
            while b"\r\n\r\n" not in request:
                request.extend(conn.recv(4096))
            lines = bytes(request).split(b"\r\n")
            headers = {}
            for line in lines[1:]:
                if b":" in line:
                    name, value = line.split(b":", 1)
                    headers[name.strip().lower().decode()] = value.strip().decode()
            assert headers.get("upgrade", "").lower() == "websocket"
            assert "sec-websocket-protocol" not in headers
            key = headers["sec-websocket-key"]
            accept = base64.b64encode(hashlib.sha1((key + GUID).encode()).digest()).decode()
            conn.sendall((
                "HTTP/1.1 101 Switching Protocols\r\n"
                "Upgrade: websocket\r\n"
                "Connection: keep-alive, Upgrade\r\n"
                f"Sec-WebSocket-Accept: {accept}\r\n\r\n"
            ).encode())

            if self.close_during_handshake:
                send_frame(conn, 8, struct.pack("!H", 1011) + b"provider_closed")
                while True:
                    _, reply_opcode, _ = read_frame(conn)
                    if reply_opcode == 8:
                        break
                return

            send_json(conn, {"type": "session.created"})
            fin, opcode, payload = read_frame(conn)
            assert fin and opcode == 1
            self.update = json.loads(payload)
            assert self.update["type"] == "session.update"
            assert self.update["session"]["audio_format"] == {"encoding": "pcm_s16le", "sample_rate": 16000}
            send_json(conn, {"type": "session.updated"})

            sent_partial = False
            resumed = False
            while True:
                fin, opcode, payload = read_frame(conn)
                if opcode == 10:  # pong to the ping injected between fragments
                    continue
                if opcode == 9:
                    send_frame(conn, 10, payload)
                    continue
                if opcode == 8:
                    break
                assert fin, "client audio events should not be fragmented"
                if opcode == 2:
                    assert self.binary
                    event = {"type": "input_audio.append"}
                    chunk = payload
                else:
                    assert opcode == 1
                    event = json.loads(payload)
                    if event["type"] == "input_audio.append":
                        assert not self.binary
                        chunk = base64.b64decode(event["audio"])
                    else:
                        chunk = b""

                if event["type"] == "input_audio.append":
                    self.audio.extend(chunk)
                    self.audio_started.set()
                    if self.early_done:
                        # Keep the connection open. The client must stop the mic
                        # itself instead of joining an endless sender.
                        send_json(conn, {"type": "transcription.done", "text": ""})
                        try:
                            while conn.recv(4096):
                                pass
                        except ConnectionResetError:
                            pass
                        return
                    if not sent_partial:
                        sent_partial = True
                        raw = json.dumps({
                            "type": "transcription.text.delta", "text": "Hel"
                        }, separators=(",", ":")).encode()
                        cut = len(raw) // 2
                        send_frame(conn, 1, raw[:cut], fin=False)
                        send_frame(conn, 9, b"mock-ping")
                        send_frame(conn, 0, raw[cut:], fin=True)
                    if (self.resume_after is not None and not resumed
                            and len(self.audio) > self.resume_after):
                        # Only deliver the second delta after the gate reopens.
                        assert len(self.audio) - len(chunk) == self.resume_after
                        send_json(conn, {"type": "transcription.text.delta", "text": "lo again"})
                        resumed = True
                elif event["type"] == "input_audio.flush":
                    raise AssertionError("a pause must not finalize the transcription")
                elif event["type"] == "input_audio.end":
                    self.ended = True
                    if self.audio and not resumed:
                        send_json(conn, {"type": "transcription.text.delta", "text": "lo"})
                    send_json(conn, {
                        "type": "transcription.done",
                        "text": "Hello again" if resumed else ("Hello" if self.audio else ""),
                        "usage": {"prompt_audio_seconds": 1},
                    })
                    # The client initiates close after done. An extra unread
                    # close frame can cause a TCP reset on Windows.
                    while True:
                        _, reply_opcode, _ = read_frame(conn)
                        if reply_opcode == 8:
                            break
                    break
                else:
                    raise AssertionError(f"unexpected client event: {event}")
        except Exception as exc:  # reported in the main thread below
            self.error = exc
        finally:
            if conn is not None:
                conn.close()
            self.sock.close()

    def finish(self):
        self.thread.join(20)
        assert not self.thread.is_alive(), "mock server did not finish"
        if self.error:
            raise self.error


def clean_env():
    env = os.environ.copy()
    for key in list(env):
        if "proxy" in key.lower():
            del env[key]
    return env


def base_command(executable, server):
    return [
        executable,
        "--endpoint", f"ws://127.0.0.1:{server.port}/api/alpha/realtime?model=mock",
        "--api-key", "dummy",
        "--chunk-bytes", "1024",
        "--verbose",
    ]


def run_case(executable, binary=False):
    server = MockServer(binary=binary)
    server.start()
    command = base_command(executable, server)
    if binary:
        command.append("--binary")
    pcm = bytes(range(256)) * 16
    process = subprocess.Popen(
        command,
        cwd=ROOT,
        env=clean_env(),
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    stdout, stderr = process.communicate(pcm, timeout=25)
    server.finish()
    assert process.returncode == 0, (process.returncode, stdout, stderr, server.error)
    assert stdout == b"Hello\n", (stdout, stderr)
    assert bytes(server.audio) == pcm, (len(server.audio), len(pcm))
    print(("binary" if binary else "base64") + ": exact transcript and audio verified")


def run_vad_case(executable, binary=False, silent=False):
    quiet = bytes(640)  # 20 ms
    speech = struct.pack("<hh", -2000, 2000) * 160
    # A click is not speech. The first burst closes, the next ends mid-frame.
    pcm = quiet * 12 + speech + quiet * 20
    first = quiet * 10 + speech * 6 + quiet * 30
    second = quiet * 10 + speech * 4 + speech[:78]
    server = MockServer(binary=binary, resume_after=len(first))
    server.start()
    command = base_command(executable, server) + ["--vad", "--vad-threshold-db=-42"]
    if binary:
        command.append("--binary")
    if not silent:
        pcm += speech * 6 + quiet * 60 + speech * 4 + speech[:78]
    result = subprocess.run(command, cwd=ROOT, env=clean_env(), input=pcm,
                            capture_output=True, timeout=25)
    server.finish()
    assert result.returncode == 0, result.stderr
    assert server.ended
    assert result.stdout == (b"" if silent else b"Hello again\n"), result.stdout
    assert server.audio == (b"" if silent else first + second), len(server.audio)
    states = [line.split()[-1] for line in result.stderr.splitlines()
              if line.startswith(b"realtime-stt: vad ")]
    assert states == [b"standby", b"listening"] * 2 if not silent else states == [b"standby"], states
    print(f"vad: binary={binary} silent={silent}, PCM, transcript, end and states verified")


def run_close_case(executable):

    server = MockServer(close_during_handshake=True)
    server.start()
    process = subprocess.Popen(
        base_command(executable, server),
        cwd=ROOT,
        env=clean_env(),
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    stdout, stderr = process.communicate(timeout=25)
    server.finish()
    assert process.returncode == 1, (process.returncode, stdout, stderr)
    assert stdout == b"", (stdout, stderr)
    assert b"code 1011: provider_closed" in stderr, stderr
    assert b"UnexpectedEndOfStream" not in stderr, stderr
    print("close diagnostic: peer code 1011 and reason verified")


def run_capture_case(executable, fake_ffmpeg, interrupt=False, stop_file=False, early_done=False):
    server = MockServer(early_done=early_done)
    server.start()
    env = clean_env()
    if interrupt or stop_file or early_done:
        env.pop("FAKE_FFMPEG_ONCE", None)
    else:
        env["FAKE_FFMPEG_ONCE"] = "1"
    command = base_command(executable, server) + [
        "--capture", "Fake Microphone",
        "--ffmpeg", fake_ffmpeg,
    ]
    if early_done:
        command.append("--vad")
    stop_path = None
    if stop_file:
        fd, stop_path = tempfile.mkstemp(prefix="realtime-stt-test-", suffix=".stop")
        os.close(fd)
        os.unlink(stop_path)  # The CLI polls for appearance, not contents.
        command += ["--stop-file", stop_path, "--vad"]
    process = subprocess.Popen(
        command,
        cwd=ROOT,
        env=env,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        creationflags=subprocess.CREATE_NEW_PROCESS_GROUP if interrupt else 0,
    )
    try:
        if interrupt or stop_file:
            assert server.audio_started.wait(15), "capture produced no audio"
            if interrupt:
                process.send_signal(signal.CTRL_BREAK_EVENT)
            else:
                with open(stop_path, "w") as stream:
                    stream.write("stop\n")
        stdout, stderr = process.communicate(timeout=25)
    finally:
        if process.poll() is None:
            if os.name == "nt":
                subprocess.run(["taskkill", "/PID", str(process.pid), "/T", "/F"],
                               capture_output=True)
            else:
                process.kill()
            process.communicate()
        if stop_path:
            try:
                os.unlink(stop_path)
            except FileNotFoundError:
                pass
        server.finish()

    if early_done:
        assert process.returncode != 0 and b"PrematureTranscriptionDone" in stderr, stderr
        assert stdout == b"", stdout
        print("capture: unexpected done stopped capture without a newline")
        return
    assert process.returncode == 0, (process.returncode, stdout, stderr, server.error)
    assert stdout == b"Hello\n", (stdout, stderr)
    audio = bytes(server.audio)
    pattern = bytes(range(256)) * 16
    if interrupt or stop_file:
        assert len(audio) >= len(pattern), len(audio)
        repeats = (len(audio) + len(pattern) - 1) // len(pattern)
        assert audio == (pattern * repeats)[:len(audio)], "captured PCM changed"
    else:
        assert audio == pattern, (len(audio), len(pattern))
    label = "capture interrupt" if interrupt else ("capture stop-file" if stop_file else "capture")
    print(label + f": transcript and {len(audio)} PCM bytes verified")


def main():
    executable = sys.argv[1] if len(sys.argv) > 1 else os.path.join(
        ROOT, "zig-out", "bin", "realtime-stt.exe" if os.name == "nt" else "realtime-stt"
    )
    fake_ffmpeg = sys.argv[2] if len(sys.argv) > 2 else None
    run_case(executable, binary=False)
    run_case(executable, binary=True)
    run_vad_case(executable, silent=True)
    run_vad_case(executable)
    run_vad_case(executable, binary=True)
    run_close_case(executable)
    if os.name == "nt" and fake_ffmpeg:
        run_capture_case(executable, fake_ffmpeg)
        run_capture_case(executable, fake_ffmpeg, interrupt=True)
        run_capture_case(executable, fake_ffmpeg, stop_file=True)
        run_capture_case(executable, fake_ffmpeg, early_done=True)
    else:
        print("capture: skipped (requires Windows and the fake-ffmpeg artifact)")


if __name__ == "__main__":
    main()
