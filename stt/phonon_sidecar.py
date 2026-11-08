"""Closy STT sidecar: Phonon-2.5 (Fermion Research, Parakeet TDT 0.6B v3 low-bit) on MLX.

Protocol, one JSON object per line:
  stdin   {"op":"transcribe","id":N,"pcm":"<base64 int16 LE, 16 kHz mono>"}
          {"op":"hotwords","words":["Kafka","PostgreSQL",...]}      (at most 25)
  stdout  {"ev":"ready","load_s":S}
          {"ev":"result","id":N,"text":"...","ms":M}
          {"ev":"error","id":N|null,"message":"..."}
Requests are handled strictly in order. Anything the libraries print goes to stderr, so stdout
carries protocol lines only. The process exits when stdin closes.
"""
import base64
import json
import os
import sys
import time

# Protocol on a private copy of stdout; fd 1 is pointed at stderr for library chatter.
_proto = os.fdopen(os.dup(1), "w", buffering=1, encoding="utf-8")
os.dup2(2, 1)
sys.stdout = sys.stderr


def send(obj):
    _proto.write(json.dumps(obj, ensure_ascii=False) + "\n")
    _proto.flush()


MODEL = sys.argv[1] if len(sys.argv) > 1 else "phonon-2.5"


def main():
    t0 = time.time()
    try:
        import numpy as np
        import fermion

        speech = fermion.load_speech(MODEL)
        # MLX compiles kernels on first use (the first real phrase took ~4 s without this).
        rng = np.random.default_rng(0)
        for seconds in (6.0, 3.0, 1.5):
            speech.transcribe_array((rng.standard_normal(int(16000 * seconds)) * 0.002).astype(np.float32))
    except Exception as e:  # noqa: BLE001
        send({"ev": "error", "id": None, "message": f"load {MODEL}: {e}"})
        return 1
    send({"ev": "ready", "load_s": round(time.time() - t0, 1)})

    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except ValueError:
            send({"ev": "error", "id": None, "message": "bad json"})
            continue
        op = msg.get("op")
        if op == "hotwords":
            words = [w for w in msg.get("words", []) if isinstance(w, str) and w.strip()][:25]
            try:
                speech.set_hotwords(words)
                speech.transcribe_array(np.zeros(16000 * 2, dtype=np.float32))  # compile the hotword path now
            except Exception as e:  # noqa: BLE001  (hotwords are optional)
                send({"ev": "error", "id": None, "message": f"hotwords: {e}"})
        elif op == "transcribe":
            rid = msg.get("id")
            try:
                pcm = np.frombuffer(base64.b64decode(msg["pcm"]), dtype="<i2").astype(np.float32) / 32768.0
                s = time.time()
                text, _, _ = speech.transcribe_array(pcm)
                send({"ev": "result", "id": rid, "text": text.strip(), "ms": int((time.time() - s) * 1000)})
            except Exception as e:  # noqa: BLE001
                send({"ev": "error", "id": rid, "message": str(e)})
        else:
            send({"ev": "error", "id": msg.get("id"), "message": f"unknown op {op}"})
    return 0


if __name__ == "__main__":
    sys.exit(main())
