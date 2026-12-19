$ErrorActionPreference = "Stop"

# 1. Localiza o Freefall instalado no Windows
$client = $null
$cmd = Get-Command "freefall-windows" -ErrorAction SilentlyContinue
if ($cmd) { $client = $cmd.Source }
if (-not $client) {
    $candidates = @(
        "$env:ProgramFiles\Freefall\bin\freefall-windows.exe",
        "$env:LOCALAPPDATA\Programs\Freefall\bin\freefall-windows.exe",
        "${env:ProgramFiles(x86)}\Freefall\bin\freefall-windows.exe"
    )
    $client = $candidates | Where-Object { Test-Path $_ } | Select-Object -First 1
}
if (-not $client) {
    throw "freefall-windows.exe nao encontrado. Instale o Freefall-windows-x64.msi primeiro."
}

$installRoot = Split-Path (Split-Path $client -Parent) -Parent
$pythonExe = Join-Path $installRoot "brain\python\python.exe"
if (-not (Test-Path $pythonExe)) {
    throw "Python embutido do Freefall nao encontrado em: $pythonExe"
}

# 2. Cria pasta da interface em %USERPROFILE%\.freefall-ui
$uiDir = Join-Path $env:USERPROFILE ".freefall-ui"
New-Item -ItemType Directory -Force $uiDir | Out-Null
$uiScript = Join-Path $uiDir "freefall_ui.py"

$pyCode = @'
#!/usr/bin/env python3
"""Freefall Desktop UI — interface grafica local para Windows."""

from __future__ import annotations

import atexit
import ctypes
import http.server
import json
import os
import secrets
import shutil
import socket
import subprocess
import sys
import threading
import time
import tomllib
import urllib.parse
import webbrowser
from pathlib import Path

IS_WIN = sys.platform == "win32"
NO_WIN = getattr(subprocess, "CREATE_NO_WINDOW", 0)
CONFIG_PATH = Path.home() / ".config" / "freefall" / "config.toml"
UI_TOKEN = secrets.token_urlsafe(24)

KEY_VARS = [
    "GEMINI_API_KEY",
    "OPENAI_API_KEY",
    "ANTHROPIC_API_KEY",
    "OPENROUTER_API_KEY",
]


def find_freefall_paths() -> tuple[Path | None, Path | None]:
    if IS_WIN:
        candidates = []
        which = shutil.which("freefall-windows")
        if which:
            candidates.append(Path(which))
        for base in [
            Path(os.environ.get("ProgramFiles", r"C:\Program Files")) / "Freefall",
            Path(os.environ.get("LOCALAPPDATA", "")) / "Programs" / "Freefall",
            Path(os.environ.get("ProgramFiles(x86)", r"C:\Program Files (x86)")) / "Freefall",
        ]:
            candidates.append(base / "bin" / "freefall-windows.exe")
        client = next((p for p in candidates if p.is_file()), None)
        py = None
        if client:
            cand_py = client.parent.parent / "brain" / "python" / "python.exe"
            if cand_py.is_file():
                py = cand_py
        if not py:
            py = Path(sys.executable)
        return client, py

    here = Path(__file__).resolve().parent
    client = here / "clients" / "target" / "debug" / "freefall-linux"
    if not client.is_file():
        w = shutil.which("freefall-linux")
        client = Path(w) if w else None
    py = here / ".venv" / "bin" / "python"
    if not py.is_file():
        py = Path(sys.executable)
    return client, py


def read_win_user_env() -> dict[str, str]:
    if not IS_WIN:
        return {}
    import winreg

    out: dict[str, str] = {}
    try:
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, "Environment") as key:
            i = 0
            while True:
                try:
                    name, val, _ = winreg.EnumValue(key, i)
                    if isinstance(val, str):
                        out[name] = val
                    i += 1
                except OSError:
                    break
    except OSError:
        pass
    return out


def set_win_user_env(name: str, value: str) -> None:
    os.environ[name] = value
    if not IS_WIN:
        return
    import winreg

    with winreg.OpenKey(
        winreg.HKEY_CURRENT_USER, "Environment", 0, winreg.KEY_SET_VALUE
    ) as key:
        if value:
            winreg.SetValueEx(key, name, 0, winreg.REG_SZ, value)
        else:
            try:
                winreg.DeleteValue(key, name)
            except FileNotFoundError:
                pass
    try:
        ctypes.windll.user32.SendMessageTimeoutW(
            0xFFFF, 0x001A, 0, "Environment", 0x0002, 1000, None
        )
    except Exception:
        pass


def effective_env() -> dict[str, str]:
    env = dict(os.environ)
    env.update(read_win_user_env())
    return env


def read_config() -> dict[str, object]:
    cfg: dict[str, object] = {
        "provider": "gemini:gemini-3.1-flash-lite",
        "decider": "local",
        "dry_run": True,
        "stt_language": "pt-BR",
        "confirmations": True,
    }
    if CONFIG_PATH.is_file():
        try:
            data = tomllib.loads(CONFIG_PATH.read_text(encoding="utf-8-sig"))
            for k in ("provider", "decider", "dry_run", "stt_language", "confirmations"):
                if k in data:
                    cfg[k] = data[k]
        except Exception:
            pass
    return cfg


def write_config(cfg: dict[str, object]) -> None:
    CONFIG_PATH.parent.mkdir(parents=True, exist_ok=True)

    def q(s: object) -> str:
        return json.dumps(str(s), ensure_ascii=True)

    lines = [
        f"provider = {q(cfg.get('provider', 'fake:demo'))}",
        f"decider = {q(cfg.get('decider', 'local'))}",
        f"dry_run = {'true' if cfg.get('dry_run', True) else 'false'}",
        f"stt_language = {q(cfg.get('stt_language', 'pt-BR'))}",
        f"confirmations = {'true' if cfg.get('confirmations', True) else 'false'}",
        "",
    ]
    CONFIG_PATH.write_text("\n".join(lines), encoding="ascii")


def pick_port(preferred: int = 8766) -> int:
    for p in range(preferred, preferred + 20):
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
            if s.connect_ex(("127.0.0.1", p)) != 0:
                return p
    return 0


class FreefallManager:
    def __init__(self) -> None:
        self.client_exe, self.brain_py = find_freefall_paths()
        self.lock = threading.Lock()
        self.owner_token = secrets.token_hex(32)
        self.brain_port = pick_port(8765)
        self.brain_url = f"ws://127.0.0.1:{self.brain_port}/v1/session"
        self.brain_proc: subprocess.Popen[str] | None = None
        self.brain_logs: list[str] = []
        self.brain_state = "starting"
        self.brain_note = ""
        self.active_proc: subprocess.Popen[str] | None = None
        self.active_run_id: str | None = None
        self.runs: dict[str, dict[str, object]] = {}
        self.run_order: list[str] = []
        atexit.register(self.shutdown)

    def _base_env(self) -> dict[str, str]:
        env = effective_env()
        env["FREEFALL_OWNER_TOKEN"] = self.owner_token
        env["FREEFALL_OWNER_BRAIN"] = self.brain_url
        return env

    def _probe_brain(self) -> int:
        if not self.client_exe:
            return -1
        try:
            res = subprocess.run(
                [str(self.client_exe), "--fake", "--brain", self.brain_url],
                env=self._base_env(),
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=5,
                creationflags=NO_WIN,
            )
            return res.returncode
        except Exception:
            return 1

    def _tail_brain(self, proc: subprocess.Popen[str]) -> None:
        assert proc.stdout is not None
        for line in proc.stdout:
            text = line.rstrip()
            if text:
                with self.lock:
                    self.brain_logs.append(text)
                    if len(self.brain_logs) > 80:
                        self.brain_logs = self.brain_logs[-80:]

    def ensure_brain(self) -> None:
        with self.lock:
            if not self.client_exe:
                self.brain_state = "error"
                self.brain_note = "Cliente Freefall nao encontrado no sistema."
                return
            if not self.brain_py or not self.brain_py.is_file():
                self.brain_state = "error"
                self.brain_note = "Python do cerebro nao encontrado."
                return
            self.brain_state = "starting"
            self.brain_note = "Iniciando cerebro..."

        self.brain_port = pick_port(8765)
        self.brain_url = f"ws://127.0.0.1:{self.brain_port}/v1/session"
        self.owner_token = secrets.token_hex(32)
        cmd = [
            str(self.brain_py),
            "-I",
            "-B",
            "-m",
            "freefall.cli",
            "serve",
            "--port",
            str(self.brain_port),
            "--only-named-hosted",
        ]
        if not IS_WIN:
            cmd = [
                str(self.brain_py),
                "-m",
                "freefall.cli",
                "serve",
                "--port",
                str(self.brain_port),
                "--only-named-hosted",
            ]
        try:
            proc = subprocess.Popen(
                cmd,
                env=self._base_env(),
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                encoding="utf-8",
                errors="replace",
                creationflags=NO_WIN,
            )
        except Exception as exc:
            with self.lock:
                self.brain_state = "error"
                self.brain_note = f"Falha ao iniciar o cerebro: {exc}"
            return

        with self.lock:
            self.brain_proc = proc
            self.brain_logs.clear()
        threading.Thread(target=self._tail_brain, args=(proc,), daemon=True).start()

        for _ in range(35):
            if proc.poll() is not None:
                break
            if self._probe_brain() == 0:
                with self.lock:
                    self.brain_state = "ready"
                    self.brain_note = f"Cerebro ativo na porta {self.brain_port}"
                return
            time.sleep(0.4)

        with self.lock:
            self.brain_state = "error"
            last = self.brain_logs[-1] if self.brain_logs else f"sem resposta na porta {self.brain_port}"
            self.brain_note = f"Cerebro nao respondeu: {last}"

    def restart_brain(self) -> None:
        self.stop_active_run()
        with self.lock:
            proc = self.brain_proc
            self.brain_proc = None
        if proc and proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=3)
            except Exception:
                proc.kill()
        threading.Thread(target=self.ensure_brain, daemon=True).start()

    def stop_active_run(self) -> bool:
        with self.lock:
            proc = self.active_proc
        if proc and proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=2)
            except Exception:
                proc.kill()
            return True
        return False

    def start_run(
        self,
        text: str,
        mode: str = "dry-run",
        private_app: str = "",
        fake: bool = False,
        consent: bool = False,
        seconds: int = 45,
    ) -> tuple[str | None, str | None]:
        if not self.client_exe:
            return None, "Cliente Freefall nao encontrado."
        text = text.strip()
        if not text:
            return None, "Digite um comando antes de executar."
        if mode not in ("dry-run", "guide", "background"):
            return None, "Modo invalido."
        if mode == "background" and not private_app.strip():
            return None, "O modo Background precisa do nome do aplicativo alvo (ex.: Notepad)."
        if not fake and not consent:
            return None, "Marque a autorizacao de captura de tela antes de executar fora do modo simulado."

        with self.lock:
            if self.active_proc and self.active_proc.poll() is None:
                return None, "Ja existe uma tarefa em andamento. Aguarde ou clique em Parar."
            run_id = secrets.token_hex(6)
            run_rec: dict[str, object] = {
                "id": run_id,
                "text": text,
                "mode": mode,
                "private": private_app.strip(),
                "fake": fake,
                "status": "running",
                "exit_code": None,
                "started_at": time.strftime("%H:%M:%S"),
                "lines": [],
            }
            self.runs[run_id] = run_rec
            self.run_order.append(run_id)
            self.active_run_id = run_id

        cmd = [
            str(self.client_exe),
            "--brain",
            self.brain_url,
            "--text",
            text,
            "--mode",
            mode,
            "--seconds",
            str(seconds),
        ]
        if private_app.strip():
            cmd += ["--private", private_app.strip()]
        if fake:
            cmd.append("--fake")
        elif consent:
            cmd.append("--yes")

        def worker() -> None:
            try:
                proc = subprocess.Popen(
                    cmd,
                    env=self._base_env(),
                    stdout=subprocess.PIPE,
                    stderr=subprocess.STDOUT,
                    text=True,
                    encoding="utf-8",
                    errors="replace",
                    creationflags=NO_WIN,
                )
                with self.lock:
                    self.active_proc = proc
                assert proc.stdout is not None
                for raw in proc.stdout:
                    line = raw.rstrip()
                    if line:
                        with self.lock:
                            cast_lines = run_rec["lines"]
                            assert isinstance(cast_lines, list)
                            cast_lines.append(line)
                rc = proc.wait()
                with self.lock:
                    run_rec["exit_code"] = rc
                    run_rec["status"] = "done" if rc == 0 else "error"
                    self.active_proc = None
                    if self.active_run_id == run_id:
                        self.active_run_id = None
            except Exception as exc:
                with self.lock:
                    cast_lines = run_rec["lines"]
                    assert isinstance(cast_lines, list)
                    cast_lines.append(f"error: {exc}")
                    run_rec["exit_code"] = 1
                    run_rec["status"] = "error"
                    self.active_proc = None
                    if self.active_run_id == run_id:
                        self.active_run_id = None

        threading.Thread(target=worker, daemon=True).start()
        return run_id, None

    def status_payload(self) -> dict[str, object]:
        env = effective_env()
        cfg = read_config()
        with self.lock:
            return {
                "brain_state": self.brain_state,
                "brain_note": self.brain_note,
                "brain_logs": self.brain_logs[-20:],
                "running": bool(self.active_proc and self.active_proc.poll() is None),
                "active_run_id": self.active_run_id,
                "config": cfg,
                "keys": {k: bool(env.get(k)) for k in KEY_VARS},
                "platform": sys.platform,
                "client_found": bool(self.client_exe),
                "runs": [self.runs[rid] for rid in self.run_order[-25:]],
            }

    def shutdown(self) -> None:
        self.stop_active_run()
        with self.lock:
            proc = self.brain_proc
            self.brain_proc = None
        if proc and proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=2)
            except Exception:
                proc.kill()


MANAGER = FreefallManager()

HTML_PAGE = r"""<!doctype html>
<html lang="pt-BR">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width,initial-scale=1" />
<title>Freefall</title>
<style>
  :root {
    --bg: #0b0e14; --panel: #121722; --panel-2: #171e2d;
    --border: rgba(255,255,255,0.08); --text: #eef2ff; --muted: #93a1be;
    --accent: #6366f1; --accent-2: #22d3ee; --ok: #22c55e; --warn: #f59e0b; --err: #ef4444;
  }
  * { box-sizing: border-box; }
  body {
    margin: 0; height: 100vh; display: flex; flex-direction: column;
    background: radial-gradient(circle at top right, rgba(99,102,241,0.14), transparent 40%), var(--bg);
    color: var(--text); font: 14px/1.5 "Segoe UI", system-ui, sans-serif; overflow: hidden;
  }
  header {
    display: flex; align-items: center; justify-content: space-between; gap: 12px;
    padding: 12px 18px; border-bottom: 1px solid var(--border);
    background: rgba(18,23,34,0.85); backdrop-filter: blur(12px);
  }
  .brand { display: flex; align-items: center; gap: 10px; font-weight: 700; font-size: 16px; }
  .logo {
    width: 28px; height: 28px; border-radius: 8px;
    background: linear-gradient(135deg, var(--accent), var(--accent-2));
    display: grid; place-items: center; font-weight: 800; color: #08101c; font-size: 15px;
  }
  .pills { display: flex; align-items: center; gap: 8px; flex-wrap: wrap; }
  .pill {
    display: inline-flex; align-items: center; gap: 7px; padding: 5px 11px;
    border-radius: 999px; font-size: 12px; background: var(--panel-2);
    border: 1px solid var(--border); color: var(--muted);
  }
  .dot { width: 8px; height: 8px; border-radius: 50%; background: var(--warn); }
  .dot.ready { background: var(--ok); box-shadow: 0 0 10px rgba(34,197,94,0.6); }
  .dot.error, .dot.conflict { background: var(--err); }
  .btn {
    border: 1px solid var(--border); background: var(--panel-2); color: var(--text);
    padding: 7px 12px; border-radius: 9px; cursor: pointer; font-size: 12.5px; font-weight: 600;
  }
  .btn:hover { border-color: rgba(255,255,255,0.22); background: #1e273a; }
  .btn.primary { background: linear-gradient(135deg, var(--accent), #4f46e5); border-color: transparent; color: #fff; }
  .btn.danger { background: rgba(239,68,68,0.16); border-color: rgba(239,68,68,0.4); color: #fca5a5; }
  .btn:disabled { opacity: 0.45; cursor: not-allowed; }
  main { flex: 1; display: flex; flex-direction: column; min-height: 0; max-width: 960px; width: 100%; margin: 0 auto; padding: 14px 18px 16px; gap: 12px; }
  .banner {
    padding: 10px 13px; border-radius: 10px; font-size: 12.5px;
    border: 1px solid rgba(245,158,11,0.35); background: rgba(245,158,11,0.09); color: #fde68a;
    display: none; align-items: center; justify-content: space-between; gap: 10px;
  }
  .banner.show { display: flex; }
  .feed { flex: 1; overflow-y: auto; display: flex; flex-direction: column; gap: 12px; padding-right: 4px; }
  .empty { margin: auto; text-align: center; max-width: 460px; color: var(--muted); }
  .empty h2 { color: var(--text); margin: 0 0 6px; font-size: 20px; }
  .suggestions { display: flex; flex-wrap: wrap; gap: 8px; justify-content: center; margin-top: 14px; }
  .chip { background: var(--panel); border: 1px solid var(--border); color: var(--text); padding: 7px 12px; border-radius: 999px; font-size: 12px; cursor: pointer; }
  .chip:hover { border-color: var(--accent); background: rgba(99,102,241,0.12); }
  .card { background: var(--panel); border: 1px solid var(--border); border-radius: 14px; padding: 13px 15px; display: flex; flex-direction: column; gap: 9px; }
  .card-head { display: flex; align-items: center; justify-content: space-between; gap: 10px; }
  .task-text { font-weight: 600; font-size: 14.5px; }
  .meta { font-size: 11.5px; color: var(--muted); display: flex; gap: 8px; align-items: center; }
  .tag { padding: 2px 8px; border-radius: 999px; background: var(--panel-2); border: 1px solid var(--border); font-size: 11px; }
  .tag.ok { color: #86efac; border-color: rgba(34,197,94,0.35); }
  .tag.err { color: #fca5a5; border-color: rgba(239,68,68,0.4); }
  .tag.run { color: #93c5fd; border-color: rgba(59,130,246,0.4); }
  .say-box { background: rgba(99,102,241,0.12); border: 1px solid rgba(99,102,241,0.3); border-radius: 10px; padding: 10px 12px; color: #e0e7ff; }
  .err-box { background: rgba(239,68,68,0.11); border: 1px solid rgba(239,68,68,0.32); border-radius: 10px; padding: 9px 12px; color: #fecaca; font-size: 12.5px; }
  details summary { cursor: pointer; font-size: 12px; color: var(--muted); user-select: none; }
  pre.log { margin: 6px 0 0; padding: 10px; border-radius: 8px; background: #080b10; border: 1px solid var(--border); color: #b7c4de; font: 12px/1.45 Consolas, monospace; white-space: pre-wrap; word-break: break-word; max-height: 220px; overflow-y: auto; }
  .composer { background: var(--panel); border: 1px solid var(--border); border-radius: 14px; padding: 12px; display: flex; flex-direction: column; gap: 10px; }
  .controls { display: flex; align-items: center; gap: 8px; flex-wrap: wrap; }
  .seg { display: inline-flex; background: #0a0d13; padding: 3px; border-radius: 9px; border: 1px solid var(--border); }
  .seg button { border: 0; background: transparent; color: var(--muted); padding: 5px 10px; border-radius: 7px; cursor: pointer; font-size: 12px; font-weight: 600; }
  .seg button.active { background: var(--panel-2); color: var(--text); }
  input[type="text"], input[type="password"], select { background: #0a0d13; border: 1px solid var(--border); color: var(--text); border-radius: 9px; padding: 8px 11px; font: inherit; outline: none; }
  input:focus, select:focus { border-color: var(--accent); }
  .input-row { display: flex; gap: 8px; align-items: center; }
  .input-row input { flex: 1; padding: 11px 13px; font-size: 14px; }
  label.check { display: inline-flex; align-items: center; gap: 6px; font-size: 12px; color: var(--muted); cursor: pointer; }
  .consent-row { display: flex; align-items: center; justify-content: space-between; gap: 10px; flex-wrap: wrap; font-size: 12px; color: var(--muted); }
  .modal-bg { position: fixed; inset: 0; background: rgba(0,0,0,0.65); backdrop-filter: blur(4px); display: none; place-items: center; padding: 16px; z-index: 20; }
  .modal-bg.open { display: grid; }
  .modal { width: 100%; max-width: 500px; background: var(--panel); border: 1px solid var(--border); border-radius: 16px; padding: 18px; display: flex; flex-direction: column; gap: 13px; }
  .modal h3 { margin: 0; font-size: 16px; }
  .field { display: flex; flex-direction: column; gap: 5px; }
  .field label { font-size: 12px; color: var(--muted); font-weight: 600; }
  .row { display: flex; gap: 8px; align-items: center; }
  .row > * { flex: 1; }
  .key-status { font-size: 11.5px; color: var(--muted); }
</style>
</head>
<body>
<header>
  <div class="brand"><div class="logo">F</div><span>Freefall</span></div>
  <div class="pills">
    <span class="pill"><span id="brainDot" class="dot"></span><span id="brainLabel">Conectando...</span></span>
    <span class="pill" id="modelPill">modelo: ...</span>
    <button class="btn" onclick="restartBrain()">Reiniciar Cerebro</button>
    <button class="btn" onclick="openSettings()">Configuracoes</button>
    <button class="btn danger" onclick="shutdownApp()">Sair</button>
  </div>
</header>

<main>
  <div id="warnBanner" class="banner">
    <span id="warnText"></span>
    <button class="btn" onclick="restartBrain()">Tentar novamente</button>
  </div>
  <div id="feed" class="feed">
    <div class="empty" id="emptyState">
      <h2>O que o Freefall deve fazer?</h2>
      <p>Digite um comando abaixo. Em <b>Dry-run</b> ele analisa sua tela e mostra o plano sem clicar nem digitar. Pressione <b>Esc 2x</b> para parar tudo.</p>
      <div class="suggestions">
        <button class="chip" onclick="usePrompt('Descreva o que esta aberto na minha tela')">Descrever minha tela</button>
        <button class="chip" onclick="usePrompt('Mostre onde clicar para abrir as configuracoes')">Onde clicar nas configuracoes</button>
        <button class="chip" onclick="usePrompt('Faca um teste de dry run')">Teste rapido</button>
      </div>
    </div>
  </div>
  <div class="composer">
    <div class="controls">
      <div class="seg" id="modeSeg">
        <button data-mode="dry-run" class="active" onclick="setMode('dry-run')">Dry-run</button>
        <button data-mode="guide" onclick="setMode('guide')">Guide</button>
        <button data-mode="background" onclick="setMode('background')">Background</button>
      </div>
      <input id="privateApp" type="text" placeholder="App alvo (ex.: Notepad)" style="width:190px;display:none" />
      <label class="check"><input type="checkbox" id="fakeToggle" onchange="syncControls()" /> Modo simulado (--fake)</label>
    </div>
    <div class="input-row">
      <input id="taskInput" type="text" placeholder="Digite sua tarefa em portugues e aperte Enter..." onkeydown="if(event.key==='Enter') runTask()" />
      <button id="stopBtn" class="btn danger" style="display:none" onclick="stopTask()">Parar</button>
      <button id="runBtn" class="btn primary" onclick="runTask()">Executar</button>
    </div>
    <div class="consent-row">
      <label class="check" id="consentLabel">
        <input type="checkbox" id="consentBox" />
        Autorizo capturar minha tela e enviar ao provedor configurado
      </label>
      <span>Atalho de parada: <b>Esc 2x</b></span>
    </div>
  </div>
</main>

<div id="settingsModal" class="modal-bg" onclick="if(event.target===this) closeSettings()">
  <div class="modal">
    <h3>Configuracoes do Freefall</h3>
    <div class="field">
      <label>Modelo / Provedor (preset)</label>
      <select id="providerPreset" onchange="document.getElementById('providerInput').value=this.value">
        <option value="gemini:gemini-3.1-flash-lite">Gemini 3.1 Flash Lite (padrao)</option>
        <option value="gemini:gemini-2.5-flash">Gemini 2.5 Flash</option>
        <option value="openai:gpt-6-luna">OpenAI GPT-6 Luna</option>
        <option value="anthropic:claude-haiku-5-5">Anthropic Claude Haiku 5.5</option>
        <option value="openrouter:anthropic/claude-haiku-5.5">OpenRouter Claude Haiku 5.5</option>
        <option value="ollama:qwen3-vl:8b">Ollama Local (qwen3-vl:8b)</option>
        <option value="fake:demo">Demo Offline (sem API key)</option>
      </select>
    </div>
    <div class="field">
      <label>Spec do provedor (editavel)</label>
      <input id="providerInput" type="text" placeholder="gemini:gemini-3.1-flash-lite" />
    </div>
    <div class="row">
      <div class="field"><label>Idioma</label><input id="langInput" type="text" value="pt-BR" /></div>
      <div class="field">
        <label>Safety decider</label>
        <select id="deciderInput">
          <option value="local">local (offline / rapido)</option>
          <option value="openai:gpt-6-luna">openai:gpt-6-luna</option>
        </select>
      </div>
    </div>
    <div class="field">
      <label>Atualizar chave de API (salva nas variaveis do usuario Windows)</label>
      <div class="row">
        <select id="keyVarSelect" style="max-width:190px">
          <option value="GEMINI_API_KEY">GEMINI_API_KEY</option>
          <option value="OPENAI_API_KEY">OPENAI_API_KEY</option>
          <option value="ANTHROPIC_API_KEY">ANTHROPIC_API_KEY</option>
          <option value="OPENROUTER_API_KEY">OPENROUTER_API_KEY</option>
        </select>
        <input id="keyValueInput" type="password" placeholder="Deixe vazio para manter a atual" />
      </div>
      <div id="keyStatus" class="key-status"></div>
    </div>
    <div class="row" style="justify-content:flex-end;margin-top:4px">
      <button class="btn" style="flex:0" onclick="closeSettings()">Cancelar</button>
      <button class="btn primary" style="flex:0" onclick="saveSettings()">Salvar e Reiniciar Cerebro</button>
    </div>
  </div>
</div>

<script>
const TOKEN = new URLSearchParams(location.search).get("token") || "";
let currentMode = "dry-run", lastState = null, lastRunsJson = "";

async function api(path, body) {
  const opts = { headers: { "X-Freefall-Token": TOKEN } };
  if (body !== undefined) {
    opts.method = "POST";
    opts.headers["Content-Type"] = "application/json";
    opts.body = JSON.stringify(body);
  }
  const r = await fetch(path, opts);
  const data = await r.json();
  if (!r.ok) throw new Error(data.error || "Erro na requisicao");
  return data;
}
function setMode(m) {
  currentMode = m;
  document.querySelectorAll("#modeSeg button").forEach(b => b.classList.toggle("active", b.dataset.mode === m));
  syncControls();
}
function syncControls() {
  document.getElementById("privateApp").style.display = currentMode === "background" ? "block" : "none";
  document.getElementById("consentLabel").style.opacity = document.getElementById("fakeToggle").checked ? "0.45" : "1";
}
function usePrompt(t) { const i = document.getElementById("taskInput"); i.value = t; i.focus(); }
function esc(s) { return String(s).replace(/[&<>"]/g, c => ({"&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;"}[c])); }
function renderRuns(runs) {
  const key = JSON.stringify(runs || []);
  if (key === lastRunsJson) return;
  lastRunsJson = key;
  const feed = document.getElementById("feed");
  if (!runs || !runs.length) return;
  const atBottom = feed.scrollHeight - feed.scrollTop - feed.clientHeight < 60;
  feed.innerHTML = runs.map(r => {
    const says = r.lines.filter(l => l.startsWith("say:")).map(l => l.slice(4).trim());
    const errs = r.lines.filter(l => l.startsWith("error:")).map(l => l.slice(6).trim());
    const stClass = r.status === "done" ? "ok" : (r.status === "error" ? "err" : "run");
    const stText = r.status === "done" ? "concluido" : (r.status === "error" ? "erro" : "executando...");
    const modeTag = r.fake ? `${r.mode} · fake` : (r.private ? `${r.mode} · ${r.private}` : r.mode);
    return `<div class="card">
      <div class="card-head">
        <div class="task-text">${esc(r.text)}</div>
        <div class="meta"><span class="tag">${esc(modeTag)}</span><span class="tag ${stClass}">${stText}</span><span>${esc(r.started_at)}</span></div>
      </div>
      ${says.map(s => `<div class="say-box">${esc(s)}</div>`).join("")}
      ${errs.map(e => `<div class="err-box">${esc(e)}</div>`).join("")}
      ${r.lines.length ? `<details ${says.length || errs.length ? "" : "open"}><summary>Detalhes da execucao (${r.lines.length} linhas)</summary><pre class="log">${esc(r.lines.join("\n"))}</pre></details>` : `<div class="meta">Aguardando resposta do cerebro...</div>`}
    </div>`;
  }).join("");
  if (atBottom) feed.scrollTop = feed.scrollHeight;
}
async function poll() {
  try {
    const s = await api("/api/status");
    lastState = s;
    document.getElementById("brainDot").className = "dot " + s.brain_state;
    const labels = { ready: "Cerebro pronto", starting: "Iniciando cerebro...", error: "Erro no cerebro" };
    document.getElementById("brainLabel").textContent = labels[s.brain_state] || s.brain_state;
    document.getElementById("modelPill").textContent = "modelo: " + (s.config.provider || "?");
    const wb = document.getElementById("warnBanner");
    if (s.brain_state === "error") { document.getElementById("warnText").textContent = s.brain_note; wb.classList.add("show"); }
    else { wb.classList.remove("show"); }
    document.getElementById("runBtn").disabled = s.running || s.brain_state !== "ready";
    document.getElementById("stopBtn").style.display = s.running ? "inline-block" : "none";
    renderRuns(s.runs);
  } catch (e) {}
}
async function runTask() {
  const inp = document.getElementById("taskInput"), text = inp.value.trim();
  if (!text) return;
  try {
    await api("/api/run", {
      text, mode: currentMode,
      private: document.getElementById("privateApp").value.trim(),
      fake: document.getElementById("fakeToggle").checked,
      consent: document.getElementById("consentBox").checked,
    });
    inp.value = ""; poll();
  } catch (e) { alert(e.message); }
}
async function stopTask() { await api("/api/stop", {}); poll(); }
async function restartBrain() { await api("/api/restart-brain", {}); poll(); }
async function shutdownApp() {
  try { await api("/api/shutdown", {}); } catch (e) {}
  document.body.innerHTML = '<div style="margin:auto;text-align:center;color:#93a1be;font-family:Segoe UI,sans-serif"><h2>Freefall encerrado</h2><p>Voce pode fechar esta janela.</p></div>';
  window.close();
}
function openSettings() {
  if (lastState) {
    const c = lastState.config;
    document.getElementById("providerInput").value = c.provider || "";
    const preset = document.getElementById("providerPreset");
    if ([...preset.options].some(o => o.value === c.provider)) preset.value = c.provider;
    document.getElementById("langInput").value = c.stt_language || "pt-BR";
    document.getElementById("deciderInput").value = c.decider || "local";
    document.getElementById("keyValueInput").value = "";
    document.getElementById("keyStatus").textContent = Object.entries(lastState.keys || {}).map(([k,v]) => `${k}: ${v ? "configurada" : "ausente"}`).join(" · ");
  }
  document.getElementById("settingsModal").classList.add("open");
}
function closeSettings() { document.getElementById("settingsModal").classList.remove("open"); }
async function saveSettings() {
  try {
    await api("/api/config", {
      provider: document.getElementById("providerInput").value.trim(),
      stt_language: document.getElementById("langInput").value.trim() || "pt-BR",
      decider: document.getElementById("deciderInput").value,
      key_var: document.getElementById("keyVarSelect").value,
      key_value: document.getElementById("keyValueInput").value.trim(),
    });
    closeSettings(); poll();
  } catch (e) { alert(e.message); }
}
syncControls(); poll(); setInterval(poll, 700);
</script>
</body>
</html>
"""


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, fmt: str, *args: object) -> None:
        return

    def _send_json(self, code: int, payload: dict[str, object]) -> None:
        raw = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(raw)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(raw)

    def _check_token(self) -> bool:
        if self.headers.get("X-Freefall-Token") != UI_TOKEN:
            self._send_json(403, {"error": "Token de sessao invalido."})
            return False
        return True

    def do_GET(self) -> None:
        parsed = urllib.parse.urlsplit(self.path)
        if parsed.path == "/":
            raw = HTML_PAGE.encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)
            return
        if parsed.path == "/api/status":
            if not self._check_token():
                return
            self._send_json(200, MANAGER.status_payload())
            return
        self._send_json(404, {"error": "Not found"})

    def do_POST(self) -> None:
        if not self._check_token():
            return
        length = int(self.headers.get("Content-Length") or "0")
        body = json.loads(self.rfile.read(length).decode("utf-8") or "{}") if length else {}
        path = urllib.parse.urlsplit(self.path).path

        if path == "/api/run":
            run_id, err = MANAGER.start_run(
                text=str(body.get("text", "")),
                mode=str(body.get("mode", "dry-run")),
                private_app=str(body.get("private", "")),
                fake=bool(body.get("fake", False)),
                consent=bool(body.get("consent", False)),
            )
            if err:
                self._send_json(400, {"error": err})
            else:
                self._send_json(200, {"run_id": run_id})
            return

        if path == "/api/stop":
            self._send_json(200, {"stopped": MANAGER.stop_active_run()})
            return

        if path == "/api/restart-brain":
            MANAGER.restart_brain()
            self._send_json(200, {"ok": True})
            return

        if path == "/api/shutdown":
            self._send_json(200, {"ok": True})
            def _bye() -> None:
                time.sleep(0.2)
                MANAGER.shutdown()
                self.server.shutdown()
            threading.Thread(target=_bye, daemon=True).start()
            return

        if path == "/api/config":
            cfg = read_config()
            if body.get("provider"):
                cfg["provider"] = str(body["provider"]).strip()
            if body.get("decider"):
                cfg["decider"] = str(body["decider"]).strip()
            if body.get("stt_language"):
                cfg["stt_language"] = str(body["stt_language"]).strip()
            write_config(cfg)
            kv = str(body.get("key_var", ""))
            val = str(body.get("key_value", "")).strip()
            if kv in KEY_VARS and val:
                set_win_user_env(kv, val)
            MANAGER.restart_brain()
            self._send_json(200, {"ok": True})
            return

        self._send_json(404, {"error": "Not found"})


def open_app_window(url: str) -> None:
    if IS_WIN:
        candidates = [
            Path(os.environ.get("ProgramFiles(x86)", r"C:\Program Files (x86)"))
            / "Microsoft" / "Edge" / "Application" / "msedge.exe",
            Path(os.environ.get("ProgramFiles", r"C:\Program Files"))
            / "Microsoft" / "Edge" / "Application" / "msedge.exe",
            Path(os.environ.get("ProgramFiles", r"C:\Program Files"))
            / "Google" / "Chrome" / "Application" / "chrome.exe",
        ]
        for exe in candidates:
            if exe.is_file():
                subprocess.Popen(
                    [str(exe), f"--app={url}", "--window-size=960,720"],
                    creationflags=NO_WIN,
                )
                return
    webbrowser.open(url)


def main() -> None:
    no_open = "--no-open" in sys.argv
    port = pick_port(8780)
    server = http.server.ThreadingHTTPServer(("127.0.0.1", port), Handler)
    url = f"http://127.0.0.1:{port}/?token={UI_TOKEN}"
    print(f"Freefall UI listening on {url}", flush=True)
    threading.Thread(target=MANAGER.ensure_brain, daemon=True).start()
    if not no_open:
        threading.Timer(0.5, open_app_window, args=(url,)).start()
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        MANAGER.shutdown()
        server.server_close()


if __name__ == "__main__":
    main()
'@

[System.IO.File]::WriteAllText($uiScript, $pyCode, [System.Text.UTF8Encoding]::new($false))

# 3. Cria launcher oculto (zero janela de CMD!)
$vbsPath = Join-Path $uiDir "launch.vbs"
$vbs = "Set sh = CreateObject(""WScript.Shell"")`r`nsh.Run """"""$pythonExe"""" """"$uiScript"""""", 0, False`r`n"
[System.IO.File]::WriteAllText($vbsPath, $vbs, [System.Text.Encoding]::ASCII)

# 4. Cria atalho "Freefall UI" na Area de Trabalho
$desktop = [Environment]::GetFolderPath("Desktop")
$lnkPath = Join-Path $desktop "Freefall UI.lnk"
$ws = New-Object -ComObject WScript.Shell
$sc = $ws.CreateShortcut($lnkPath)
$sc.TargetPath = "$env:SystemRoot\System32\wscript.exe"
$sc.Arguments = "`"$vbsPath`""
$sc.WorkingDirectory = $uiDir
$sc.IconLocation = "$env:SystemRoot\System32\shell32.dll,24"
$sc.Description = "Freefall Desktop UI"
$sc.Save()

Write-Host "Freefall UI instalada! Atalho criado em: $lnkPath" -ForegroundColor Green
Start-Process "wscript.exe" -ArgumentList "`"$vbsPath`""
