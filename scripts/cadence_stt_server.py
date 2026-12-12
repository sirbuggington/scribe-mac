#!/usr/bin/env python3
"""
Cadence local loopback-only Cohere Transcribe 2 (MLX) dictation server.

- Binds strictly to 127.0.0.1:<port> with HTTP/1.1 keep-alive on 200 OK
  and Connection: close on all non-200 responses
- Strictly offline against cached Hugging Face snapshots
- Per-launch X-Cadence-Token authentication
- Accepts raw 16 kHz mono Float32 PCM over POST /transcribe_pcm (zero disk WAVs)
- Real non-silent speech-band chirp decode in POST /warm confirming generation_tokens >= 1
- Clears MLX buffer cache after every transcription request
- Supports cooperative POST /cancel (non-blocking) and POST /unload
- Immediate exit via --watch-stdin EOF watchdog thread if parent crashes or is SIGKILL'd
"""

import argparse
from collections import OrderedDict
import gc
import hmac
import json
import math
import os
import selectors
import signal
import socketserver
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Any, Dict, Optional, Tuple
from urllib.parse import parse_qs, urlparse

os.environ["HF_HUB_OFFLINE"] = "1"
os.environ["TRANSFORMERS_OFFLINE"] = "1"
os.environ["HF_HUB_DISABLE_TELEMETRY"] = "1"

import mlx.core as mx
import numpy as np

load_stt_model: Any = None

SUPPORTED_LANGUAGES = {
    "auto", "ar", "de", "el", "en", "es", "fr",
    "it", "ja", "ko", "nl", "pl", "pt", "vi", "zh",
}

MODEL_2B = "mlx-community/cohere-transcribe-2.0-8bit"
MODEL_NANO = "mlx-community/cohere-transcribe-2.0-nano-bf16"
TARGET_SAMPLE_RATE = 16000
MAX_PCM_BYTES = 20 * 1024 * 1024  # ~5.2 minutes of 16 kHz mono Float32
MAX_JSON_BYTES = 65536
MAX_CANCEL_HISTORY = 256


def _make_warmup_chirp(duration_sec: float = 0.5, sample_rate: int = TARGET_SAMPLE_RATE) -> np.ndarray:
    """Deterministic 0.5s speech-band modulated chirp that forces encoder + incremental decoder compile."""
    n = int(round(duration_sec * sample_rate))
    t = np.linspace(0.0, duration_sec, n, endpoint=False, dtype=np.float32)
    # Modulated formant-like chirp (180 Hz -> 680 Hz with 2nd/3rd harmonics)
    phase = 2.0 * math.pi * (180.0 * t + 500.0 * (t ** 2))
    env = np.sin(math.pi * t / duration_sec).astype(np.float32)
    wave = (
        0.18 * np.sin(phase)
        + 0.10 * np.sin(2.0 * phase + 0.4)
        + 0.06 * np.sin(3.0 * phase + 1.1)
    ).astype(np.float32)
    return np.ascontiguousarray(wave * env, dtype=np.float32)


def _clear_mlx_cache() -> None:
    if hasattr(mx, "clear_cache"):
        mx.clear_cache()
    elif hasattr(mx, "metal") and hasattr(mx.metal, "clear_cache"):
        mx.metal.clear_cache()


class RequestCancelledError(Exception):
    pass


class DictationModelManager:
    def __init__(self, model_2b: str = MODEL_2B, model_nano: str = MODEL_NANO):
        self.model_2b_id = model_2b
        self.model_nano_id = model_nano

        self._model_lock = threading.Lock()
        self._state_lock = threading.Lock()
        self._active_mode: Optional[str] = None
        self._active_model_id: Optional[str] = None
        self._model: Any = None
        self._warmed_mode: Optional[str] = None
        self._last_used: float = time.monotonic()
        self._active_requests: int = 0
        self._shutting_down: bool = False
        self._cancelled_ids: "OrderedDict[str, float]" = OrderedDict()
        self._inflight_done: Dict[str, threading.Event] = {}
        self._warmup_audio = _make_warmup_chirp(0.5, TARGET_SAMPLE_RATE)

    def _repo_for_mode(self, mode: str) -> Tuple[str, str]:
        norm = "nano" if str(mode).strip().lower() == "nano" else "2b"
        return norm, (self.model_nano_id if norm == "nano" else self.model_2b_id)

    def mark_shutting_down(self) -> None:
        with self._state_lock:
            self._shutting_down = True
            for req_id in list(self._inflight_done.keys()):
                self._cancelled_ids[req_id] = time.monotonic()

    def is_shutting_down(self) -> bool:
        with self._state_lock:
            return self._shutting_down

    def is_idle_ready_to_exit(self, idle_timeout: float) -> bool:
        if idle_timeout <= 0:
            return False
        with self._state_lock:
            if self._active_requests > 0:
                return False
            return (time.monotonic() - self._last_used) >= idle_timeout

    def begin_request(self, request_id: Optional[str]) -> Tuple[bool, Optional[threading.Event]]:
        with self._state_lock:
            if self._shutting_down:
                return False, None
            self._active_requests += 1
            self._last_used = time.monotonic()
            done_ev: Optional[threading.Event] = None
            if request_id:
                done_ev = threading.Event()
                self._inflight_done[request_id] = done_ev
            return True, done_ev

    def end_request(self, request_id: Optional[str], done_ev: Optional[threading.Event]) -> None:
        with self._state_lock:
            self._active_requests = max(0, self._active_requests - 1)
            self._last_used = time.monotonic()
            if request_id and self._inflight_done.get(request_id) is done_ev:
                self._inflight_done.pop(request_id, None)
            if done_ev is not None:
                done_ev.set()

    def is_cancelled(self, request_id: Optional[str]) -> bool:
        with self._state_lock:
            if self._shutting_down:
                return True
            if request_id and request_id in self._cancelled_ids:
                return True
            return False

    def cancel_request(self, request_id: str, wait_sec: float = 0.0) -> Dict[str, Any]:
        with self._state_lock:
            self._cancelled_ids[request_id] = time.monotonic()
            self._cancelled_ids.move_to_end(request_id)
            while len(self._cancelled_ids) > MAX_CANCEL_HISTORY:
                self._cancelled_ids.popitem(last=False)
            done_ev = self._inflight_done.get(request_id)
            self._last_used = time.monotonic()

        if done_ev is None:
            return {"cancelled": True, "drained": True}
        clamped = max(0.0, min(float(wait_sec), 2.5))
        drained = done_ev.wait(timeout=clamped) if clamped > 0 else done_ev.is_set()
        return {"cancelled": True, "drained": bool(drained)}

    def status(self) -> Dict[str, Any]:
        with self._state_lock:
            active_reqs = self._active_requests
            shutting_down = self._shutting_down
        return {
            "status": "shutting_down" if shutting_down else "ok",
            "active_mode": self._active_mode,
            "active_model": self._active_model_id,
            "warmed_mode": self._warmed_mode,
            "busy": active_reqs > 0,
            "active_requests": active_reqs,
        }

    def _unload_locked(self) -> None:
        if self._model is not None:
            self._model = None
            self._active_mode = None
            self._active_model_id = None
            self._warmed_mode = None
            gc.collect()
            _clear_mlx_cache()

    def unload(self) -> Dict[str, Any]:
        with self._model_lock:
            self._unload_locked()
        return {"unloaded": True}

    def _ensure_loaded_locked(self, mode: str) -> Tuple[str, str]:
        norm_mode, target_id = self._repo_for_mode(mode)
        if self._model is not None and self._active_model_id == target_id:
            return norm_mode, target_id
        self._unload_locked()
        self._model = load_stt_model(target_id)
        self._active_mode = norm_mode
        self._active_model_id = target_id
        self._warmed_mode = None
        return norm_mode, target_id

    def warm(self, mode: str = "2b", language: str = "en") -> Dict[str, Any]:
        lang = (language or "en").strip().lower()
        if lang not in SUPPORTED_LANGUAGES:
            lang = "en"
        with self._model_lock:
            started = time.perf_counter()
            norm_mode, target_id = self._ensure_loaded_locked(mode)
            if self._warmed_mode == norm_mode:
                return {
                    "ready": True,
                    "already_warm": True,
                    "mode": norm_mode,
                    "model": target_id,
                    "generation_tokens": 1,
                    "elapsed_ms": round((time.perf_counter() - started) * 1000.0, 1),
                }

            # Run a real non-silent speech-band chirp decode to compile encoder + incremental decoder graphs.
            res = self._model.generate(
                self._warmup_audio,
                sample_rate=TARGET_SAMPLE_RATE,
                language=lang,
                transcript_mode="clean",
                max_tokens=4,
                word_timestamps=False,
            )
            gen_tokens = int(getattr(res, "generation_tokens", 0) or 0)
            if gen_tokens < 1:
                # Fallback higher-amplitude burst if chirp returned EOS immediately
                burst = np.ascontiguousarray(self._warmup_audio * 2.2, dtype=np.float32)
                res = self._model.generate(
                    burst,
                    sample_rate=TARGET_SAMPLE_RATE,
                    language=lang,
                    transcript_mode="verbatim",
                    max_tokens=4,
                    word_timestamps=False,
                )
                gen_tokens = max(gen_tokens, int(getattr(res, "generation_tokens", 0) or 0))
            _clear_mlx_cache()
            elapsed_ms = round((time.perf_counter() - started) * 1000.0, 1)
            if gen_tokens < 1:
                self._warmed_mode = None
                return {
                    "ready": False,
                    "already_warm": False,
                    "mode": norm_mode,
                    "model": target_id,
                    "generation_tokens": 0,
                    "elapsed_ms": elapsed_ms,
                }
            self._warmed_mode = norm_mode
            return {
                "ready": True,
                "already_warm": False,
                "mode": norm_mode,
                "model": target_id,
                "generation_tokens": gen_tokens,
                "elapsed_ms": elapsed_ms,
            }

    def transcribe_pcm(
        self,
        pcm_bytes: bytes,
        mode: str = "2b",
        language: str = "en",
        transcript_mode: str = "clean",
        request_id: Optional[str] = None,
    ) -> Dict[str, Any]:
        if len(pcm_bytes) % 4 != 0:
            raise ValueError("PCM payload byte length must be a multiple of 4 (Float32 samples).")
        if self.is_cancelled(request_id):
            raise RequestCancelledError("Cancelled before decode")

        audio = np.frombuffer(pcm_bytes, dtype=np.float32).copy()
        if audio.size == 0:
            return {
                "text": "",
                "mode": mode,
                "model": self._active_model_id,
                "elapsed_ms": 0.0,
                "generation_tokens": 0,
            }

        # Skip digital silence cleanly without hitting Metal
        rms = float(np.sqrt(np.mean(audio * audio)))
        if rms < 1e-4:
            return {
                "text": "",
                "mode": mode,
                "model": self._active_model_id,
                "elapsed_ms": 0.0,
                "generation_tokens": 0,
            }

        # Give the decoder context around tightly cut words without delaying
        # stop or padding utterances that already have quiet boundaries.
        if audio.size <= 4 * TARGET_SAMPLE_RATE:
            edge = TARGET_SAMPLE_RATE // 20  # 50 ms
            edge_power = max(np.mean(audio[:edge] ** 2), np.mean(audio[-edge:] ** 2))
            if edge_power >= (0.5 * rms) ** 2:
                audio = np.pad(audio, (120 * TARGET_SAMPLE_RATE // 1000, 180 * TARGET_SAMPLE_RATE // 1000))

        lang = (language or "en").strip().lower()
        if lang not in SUPPORTED_LANGUAGES:
            lang = "en"
        t_mode = "verbatim" if str(transcript_mode).strip().lower() == "verbatim" else "clean"

        with self._model_lock:
            if self.is_cancelled(request_id):
                raise RequestCancelledError("Cancelled before acquiring GPU")

            started = time.perf_counter()
            norm_mode, target_id = self._ensure_loaded_locked(mode)

            try:
                result = self._model.generate(
                    audio,
                    sample_rate=TARGET_SAMPLE_RATE,
                    language=lang,
                    transcript_mode=t_mode,
                    word_timestamps=False,
                )
            finally:
                _clear_mlx_cache()

            self._warmed_mode = norm_mode
            if self.is_cancelled(request_id):
                raise RequestCancelledError("Cancelled during decode")

            text = str(getattr(result, "text", "") or "").strip()
            gen_tokens = int(getattr(result, "generation_tokens", 0) or 0)
            elapsed_ms = round((time.perf_counter() - started) * 1000.0, 1)
            return {
                "text": text,
                "mode": norm_mode,
                "model": target_id,
                "transcript_mode": t_mode,
                "elapsed_ms": elapsed_ms,
                "generation_tokens": gen_tokens,
            }


class CadenceHTTPServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(self, server_address, handler_cls, manager: DictationModelManager, auth_token: str):
        self.manager = manager
        self.auth_token = auth_token
        super().__init__(server_address, handler_cls)


class CadenceRequestHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, format: str, *args: Any) -> None:
        return

    def address_string(self) -> str:
        return self.client_address[0]

    def _send_json(self, code: int, payload: Dict[str, Any]) -> None:
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        keep_alive = code == 200
        self.close_connection = not keep_alive
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "keep-alive" if keep_alive else "close")
        self.end_headers()
        self.wfile.write(body)

    def _require_auth(self) -> bool:
        expected = self.server.auth_token
        if not expected:
            return True
        provided = self.headers.get("X-Cadence-Token", "")
        if not hmac.compare_digest(provided, expected):
            self._send_json(401, {"error": "Unauthorized"})
            return False
        return True

    def _read_body(self, max_bytes: int) -> Optional[bytes]:
        raw_len = self.headers.get("Content-Length")
        if raw_len is None:
            self._send_json(400, {"error": "Missing Content-Length"})
            return None
        try:
            length = int(raw_len)
        except ValueError:
            self._send_json(400, {"error": "Invalid Content-Length"})
            return None
        if length < 0 or length > max_bytes:
            self._send_json(413, {"error": f"Body exceeds {max_bytes} byte limit"})
            return None
        if length == 0:
            return b""
        data = self.rfile.read(length)
        if len(data) != length:
            self._send_json(400, {"error": "Truncated request body"})
            return None
        return data

    def do_GET(self) -> None:
        if not self._require_auth():
            return
        parsed = urlparse(self.path)
        if parsed.path == "/health":
            st = self.server.manager.status()
            code = 503 if st["status"] == "shutting_down" else 200
            self._send_json(code, st)
            return
        self._send_json(404, {"error": "Not found"})

    def do_POST(self) -> None:
        if not self._require_auth():
            return
        parsed = urlparse(self.path)
        path = parsed.path

        if path == "/cancel":
            raw = self._read_body(MAX_JSON_BYTES)
            if raw is None:
                return
            try:
                body = json.loads(raw.decode("utf-8")) if raw else {}
            except Exception:
                self._send_json(400, {"error": "Invalid JSON"})
                return
            req_id = str(body.get("request_id") or "")
            wait_sec = float(body.get("wait_sec") or 0.0)
            self._send_json(200, self.server.manager.cancel_request(req_id, wait_sec=wait_sec))
            return

        if path == "/unload":
            raw = self._read_body(MAX_JSON_BYTES)
            if raw is None:
                return
            self._send_json(200, self.server.manager.unload())
            return

        if path == "/warm":
            raw = self._read_body(MAX_JSON_BYTES)
            if raw is None:
                return
            try:
                body = json.loads(raw.decode("utf-8")) if raw else {}
            except Exception:
                self._send_json(400, {"error": "Invalid JSON"})
                return
            ok, ev = self.server.manager.begin_request(None)
            if not ok:
                self._send_json(503, {"error": "Server shutting down"})
                return
            try:
                res = self.server.manager.warm(
                    mode=str(body.get("mode") or "2b"),
                    language=str(body.get("language") or "en"),
                )
                self._send_json(200 if res.get("ready") else 500, res)
            except Exception as exc:
                self._send_json(500, {"error": str(exc)})
            finally:
                self.server.manager.end_request(None, ev)
            return

        if path == "/transcribe_pcm":
            ctype = (self.headers.get("Content-Type") or "").split(";", 1)[0].strip().lower()
            if ctype != "application/octet-stream":
                self._send_json(415, {"error": "Expected Content-Type: application/octet-stream"})
                return
            raw = self._read_body(MAX_PCM_BYTES)
            if raw is None:
                return
            qs = parse_qs(parsed.query)
            mode = (qs.get("mode") or [self.headers.get("X-Cadence-Mode", "2b")])[0]
            language = (qs.get("language") or [self.headers.get("X-Cadence-Language", "en")])[0]
            transcript_mode = (qs.get("transcript_mode") or [self.headers.get("X-Cadence-Transcript-Mode", "clean")])[0]
            request_id = (qs.get("request_id") or [self.headers.get("X-Cadence-Request-Id", "")])[0] or None

            ok, ev = self.server.manager.begin_request(request_id)
            if not ok:
                self._send_json(503, {"error": "Server shutting down"})
                return
            try:
                res = self.server.manager.transcribe_pcm(
                    pcm_bytes=raw,
                    mode=mode,
                    language=language,
                    transcript_mode=transcript_mode,
                    request_id=request_id,
                )
                self._send_json(200, res)
            except RequestCancelledError as exc:
                self._send_json(499, {"cancelled": True, "error": str(exc)})
            except ValueError as exc:
                self._send_json(400, {"error": str(exc)})
            except Exception as exc:
                self._send_json(500, {"error": str(exc)})
            finally:
                self.server.manager.end_request(request_id, ev)
            return

        self._send_json(404, {"error": "Not found"})


def main() -> int:
    parser = argparse.ArgumentParser(description="Cadence local Cohere Transcribe 2 MLX helper")
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--hf-home", type=str, required=True)
    parser.add_argument("--idle-timeout", type=float, default=0.0, help="Seconds idle before exit (0 = disabled)")
    parser.add_argument("--watch-stdin", action="store_true", help="Exit immediately on stdin EOF")
    parser.add_argument("--parent-pid", type=int, default=0)
    args = parser.parse_args()

    os.environ["HF_HOME"] = args.hf_home
    os.environ["HF_HUB_CACHE"] = os.path.join(args.hf_home, "hub")
    os.environ["HF_HUB_OFFLINE"] = "1"
    os.environ["TRANSFORMERS_OFFLINE"] = "1"
    os.environ["HF_HUB_DISABLE_TELEMETRY"] = "1"

    global load_stt_model
    from mlx_audio.stt.utils import load_model as _load_model
    load_stt_model = _load_model

    token = os.environ.get("CADENCE_STT_TOKEN", "")
    manager = DictationModelManager()
    httpd = CadenceHTTPServer(("127.0.0.1", args.port), CadenceRequestHandler, manager, token)

    wakeup_r, wakeup_w = os.pipe()
    os.set_blocking(wakeup_r, False)
    os.set_blocking(wakeup_w, False)

    def _wake_server() -> None:
        try:
            os.write(wakeup_w, b"x")
        except OSError:
            pass

    def _shutdown(_signum=None, _frame=None):
        manager.mark_shutting_down()
        _wake_server()

    signal.signal(signal.SIGTERM, _shutdown)
    signal.signal(signal.SIGINT, _shutdown)

    if args.watch_stdin:
        def _stdin_watchdog():
            # Blocking kernel read: 0 CPU wakeups while idle; exits immediately when parent dies/closes pipe!
            try:
                while True:
                    chunk = sys.stdin.buffer.read(1)
                    if not chunk:
                        break
            except Exception:
                pass
            os._exit(0)
        threading.Thread(target=_stdin_watchdog, daemon=True).start()

    # Only spawn a periodic monitor thread if explicitly requested WITHOUT --watch-stdin (or with non-zero --idle-timeout).
    # In normal app operation (--watch-stdin with Swift-managed two-stage idle timers), this thread is NOT started -> 0 wakeups/sec!
    if (not args.watch_stdin and args.parent_pid > 1) or args.idle_timeout > 0:
        def _monitor():
            while not manager.is_shutting_down():
                time.sleep(5.0)
                if not args.watch_stdin and args.parent_pid > 1:
                    try:
                        os.kill(args.parent_pid, 0)
                    except ProcessLookupError:
                        os._exit(0)
                    except PermissionError:
                        pass
                if args.idle_timeout > 0 and manager.is_idle_ready_to_exit(args.idle_timeout):
                    _shutdown()
                    break
        threading.Thread(target=_monitor, daemon=True).start()

    sys.stderr.write(f"[cadence_stt_server] listening on 127.0.0.1:{args.port}\n")
    sys.stderr.flush()

    # Event-driven blocking selector loop (timeout=None -> ZERO periodic 0.25s CPU wakeups at idle!)
    sel = selectors.DefaultSelector()
    sel.register(httpd.fileno(), selectors.EVENT_READ, data="http")
    sel.register(wakeup_r, selectors.EVENT_READ, data="wake")
    try:
        while not manager.is_shutting_down():
            try:
                events = sel.select(timeout=None)
            except InterruptedError:
                continue
            for key, _ in events:
                if key.data == "wake":
                    try:
                        os.read(wakeup_r, 64)
                    except OSError:
                        pass
                    break
                elif key.data == "http":
                    httpd._handle_request_noblock()
    finally:
        sel.close()
        try:
            os.close(wakeup_r)
        except OSError:
            pass
        try:
            os.close(wakeup_w)
        except OSError:
            pass
        httpd.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
