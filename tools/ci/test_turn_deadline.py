"""Exercise a fractional-second deadline through the native game, player, and local model."""

import json
import os
import socket
import subprocess
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path


def run_case(game, player, delay, expect_success, budget_ms):
    calls = []

    class Provider(BaseHTTPRequestHandler):
        def do_POST(self):
            calls.append(
                json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            )
            time.sleep(delay)
            body = json.dumps(
                {
                    "model": "fixture",
                    "stop_reason": "end_turn",
                    "content": [
                        {"type": "text", "text": '{"actions":[{"act":"noop"}]}'}
                    ],
                }
            ).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            try:
                self.wfile.write(body)
            except (BrokenPipeError, ConnectionResetError):
                pass

        def log_message(self, *args):
            pass

    with (
        ThreadingHTTPServer(("127.0.0.1", 0), Provider) as provider,
        tempfile.TemporaryDirectory() as tmp,
    ):
        thread = threading.Thread(target=provider.serve_forever, daemon=True)
        thread.start()
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        root = Path(tmp)
        config = {
            "seed": 42,
            "num_agents": 1,
            "players": [{"name": "Alpha"}],
            "tokens": ["fixture"],
            "fastMode": True,
            "maxTicks": 24,
            "maxTurns": 1,
            "turnTicks": 24,
            "wallClockBudgetSeconds": 60,
            "turnBudgetMs": budget_ms,
            "turnSpacingMs": 0,
        }
        (root / "config.json").write_text(json.dumps(config))
        env = {
            **os.environ,
            "COGAME_PORT": str(port),
            "COGAME_HOST": "127.0.0.1",
            "COGAME_CONFIG_URI": (root / "config.json").as_uri(),
            "COGAME_RESULTS_URI": (root / "results.json").as_uri(),
            "COGAME_PLAYER_FAILURE_URI": (root / "failure.json").as_uri(),
            "COWORLD_LLM_ENDPOINT": f"http://127.0.0.1:{provider.server_port}",
            "COWORLD_LLM_MODEL": "fixture",
        }
        with (
            (root / "game.log").open("w") as game_log,
            (root / "player.log").open("w") as player_log,
        ):
            server = subprocess.Popen(
                [game], env=env, stdout=game_log, stderr=subprocess.STDOUT
            )
            agent = None
            try:
                for _ in range(200):
                    if server.poll() is not None:
                        raise RuntimeError((root / "game.log").read_text())
                    try:
                        with socket.create_connection(
                            ("127.0.0.1", port), timeout=0.05
                        ):
                            break
                    except OSError:
                        time.sleep(0.025)
                agent = subprocess.Popen(
                    [player],
                    env={
                        **env,
                        "PLAYER_PROMPT": "Wait.",
                        "COWORLD_PLAYER_WS_URL": f"ws://127.0.0.1:{port}/player?slot=0&token=fixture",
                    },
                    stdout=player_log,
                    stderr=subprocess.STDOUT,
                )
                server.wait(timeout=35)
                success = (root / "results.json").exists()
                failure = (
                    json.loads((root / "failure.json").read_text())
                    if (root / "failure.json").exists()
                    else None
                )
                print(
                    f"budget={budget_ms}ms fixture_delay={delay}s calls={len(calls)} results={success} failure={failure}",
                    flush=True,
                )
                assert len(calls) == 1 and success == expect_success, (
                    root / "game.log"
                ).read_text()
                if expect_success:
                    assert server.returncode == 0 and failure is None
                else:
                    assert (
                        server.returncode != 0
                        and failure["kind"] == "episode_inconclusive"
                    )
                    assert "timeout" in failure["message"].lower()
            finally:
                for process in (server, agent):
                    if process is not None and process.poll() is None:
                        process.terminate()
                        process.wait(timeout=10)
                provider.shutdown()
                thread.join()


if __name__ == "__main__":
    game, player = (str(Path(arg).resolve()) for arg in sys.argv[1:])
    run_case(game, player, 1.25, True, 1700)
    run_case(game, player, 2.1, False, 1700)
