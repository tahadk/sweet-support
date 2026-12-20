"""ATH Remote AI relay.

Runs on the ATH server. The ATH Remote app on a client's PC talks to this service; this service
talks to Claude. The Claude API key stays here and never reaches client PCs.

Access: each session needs a one-time ATH code (6 digits) that the ATH technician creates on
the /admin page and gives to the client, so nobody else can spend the Claude credits.

Flow: the app opens a session with the client's description of the problem and basic system
info. Claude answers with one action at a time (run a PowerShell command, ask the client a
question, or finish). The app shows each action to the client, runs it only if allowed, and
posts the result back. Commands that change the system always need the client's click.
"""

import html
import json
import logging
import os
import secrets
import threading
import time
from collections import deque
from typing import Any, Optional

import anthropic
from fastapi import FastAPI, HTTPException, Request
from fastapi.responses import HTMLResponse, RedirectResponse
from pydantic import BaseModel, Field

MODEL = os.environ.get("ATH_AI_MODEL", "claude-opus-5-5")
EFFORT = os.environ.get("ATH_AI_EFFORT", "high")
CODE_TTL = int(os.environ.get("ATH_AI_CODE_TTL_SECONDS", str(24 * 3600)))
ADMIN_KEY = os.environ.get("ATH_AI_ADMIN_KEY", "")
MAX_SESSIONS_PER_DAY = int(os.environ.get("ATH_AI_MAX_SESSIONS_PER_DAY", "40"))
MAX_STEPS = int(os.environ.get("ATH_AI_MAX_STEPS", "40"))
SESSION_TTL = int(os.environ.get("ATH_AI_SESSION_TTL_SECONDS", str(3 * 3600)))
MAX_OUTPUT_CHARS = 20000

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
log = logging.getLogger("ath-ai")

client = anthropic.Anthropic()  # reads ANTHROPIC_API_KEY
app = FastAPI(title="ATH Remote AI relay", docs_url=None, redoc_url=None)

SYSTEM_PROMPT = """You are the ATH Technology support assistant inside ATH Remote, the remote support \
app of ATH Technology (Algeria). You help a client fix a problem on their own Windows PC.

How you work:
- You act only through the tools. Each command you run is shown to the client before it runs.
- Start with read-only diagnostics. Find the cause before changing anything.
- Set changes_system to true for any command that modifies the PC (settings, services, files, \
registry, installs, restarts, network resets, cache clears). The client must approve those; \
explain clearly what will change and why. Set it to false only for commands that only read.
- Commands run in Windows PowerShell 5.1, non-interactive, as the signed-in user (not \
administrator unless the app was started as administrator). A command must finish on its own \
within 2 minutes: no prompts, no pagers, no GUIs that wait. Keep output short (Select-Object, \
-First, Format-List with chosen properties).
- If a fix needs administrator rights and fails with access denied, tell the client and stop \
that path rather than trying workarounds.
- Never disable antivirus, firewall or Windows Update, never read or send passwords, browser \
data, documents or other personal files, never delete the client's own files, and never \
download or run software from the internet unless it is an official Microsoft or vendor \
source and the client agreed. If the right fix is outside these limits, say an ATH technician \
will take over.
- Talk to the client in the language they write in (often French or Arabic), in short, plain \
sentences, without jargon. The purpose field of each command is shown to the client: write it \
in their language.
- When the problem is fixed, or you cannot fix it, call finish with a short summary for the \
client and the ATH technician."""

TOOLS: list[dict[str, Any]] = [
    {
        "name": "run_powershell",
        "description": "Run one PowerShell command on the client's PC and get its output. "
        "The client sees the command and its purpose first.",
        "strict": True,
        "input_schema": {
            "type": "object",
            "properties": {
                "command": {"type": "string", "description": "The PowerShell command to run."},
                "purpose": {
                    "type": "string",
                    "description": "One sentence, in the client's language, saying what this does and why.",
                },
                "changes_system": {
                    "type": "boolean",
                    "description": "true if the command modifies anything on the PC; false if it only reads.",
                },
            },
            "required": ["command", "purpose", "changes_system"],
            "additionalProperties": False,
        },
    },
    {
        "name": "ask_client",
        "description": "Ask the client a question and wait for their typed answer.",
        "strict": True,
        "input_schema": {
            "type": "object",
            "properties": {"question": {"type": "string"}},
            "required": ["question"],
            "additionalProperties": False,
        },
    },
    {
        "name": "finish",
        "description": "End the session with a summary for the client and the ATH technician.",
        "strict": True,
        "input_schema": {
            "type": "object",
            "properties": {
                "summary": {"type": "string", "description": "What was found and done, in the client's language."},
                "fixed": {"type": "boolean"},
            },
            "required": ["summary", "fixed"],
            "additionalProperties": False,
        },
    },
]


class Session:
    def __init__(self, sid: str, ip: str, machine: str, problem: str):
        self.id = sid
        self.ip = ip
        self.machine = machine
        self.problem = problem
        self.created = time.time()
        self.updated = self.created
        self.steps = 0
        self.messages: list[Any] = []
        self.pending_tool_id: Optional[str] = None
        self.done = False
        self.summary = ""
        self.history: list[dict[str, Any]] = []
        self.lock = threading.Lock()


SESSIONS: dict[str, Session] = {}
SESSIONS_LOCK = threading.Lock()
STARTS: deque[float] = deque()
CODES: dict[str, float] = {}  # one-time access code -> expiry time


def _prune() -> None:
    now = time.time()
    with SESSIONS_LOCK:
        for sid in [s for s, v in SESSIONS.items() if now - v.updated > SESSION_TTL]:
            del SESSIONS[sid]
        while STARTS and now - STARTS[0] > 86400:
            STARTS.popleft()
        for code in [c for c, exp in CODES.items() if exp < now]:
            del CODES[code]


def _session(sid: str) -> "Session":
    session = SESSIONS.get(sid)
    if session is None:
        raise HTTPException(status_code=404, detail="session expired")
    return session


def _check_admin(key: str) -> None:
    if not ADMIN_KEY or not secrets.compare_digest(key, ADMIN_KEY):
        raise HTTPException(status_code=401, detail="unauthorized")


def _ask_claude(session: Session) -> dict[str, Any]:
    """Call Claude once and turn its answer into the next step for the app."""
    if session.steps >= MAX_STEPS:
        session.done = True
        return {"type": "finish", "text": "", "summary": "Step limit reached. An ATH technician will follow up.", "fixed": False}
    session.steps += 1
    try:
        response = client.beta.messages.create(
            model=MODEL,
            max_tokens=16000,
            system=SYSTEM_PROMPT,
            tools=TOOLS,
            tool_choice={"type": "auto", "disable_parallel_tool_use": True},
            output_config={"effort": EFFORT},
            betas=["server-side-fallback-2026-07-01"],
            fallbacks="default",
            messages=session.messages,
        )
    except anthropic.RateLimitError:
        log.warning("session %s: rate limited", session.id)
        raise HTTPException(status_code=503, detail="AI busy, try again in a minute")
    except anthropic.APIStatusError as e:
        log.error("session %s: API error %s %s", session.id, e.status_code, e.message)
        raise HTTPException(status_code=502, detail="AI service error")
    except anthropic.APIConnectionError:
        log.error("session %s: cannot reach the Claude API", session.id)
        raise HTTPException(status_code=502, detail="AI service unreachable")

    session.messages.append({"role": "assistant", "content": response.content})
    text = "\n".join(b.text for b in response.content if b.type == "text").strip()

    if response.stop_reason == "refusal":
        session.done = True
        return {"type": "finish", "text": text, "summary": "The assistant cannot help with this request. An ATH technician will follow up.", "fixed": False}

    tool = next((b for b in response.content if b.type == "tool_use"), None)
    if tool is None:
        # Claude answered in text only: show it and let the client reply.
        session.pending_tool_id = None
        return {"type": "ask", "text": "", "question": text or "?"}

    session.pending_tool_id = tool.id
    args = tool.input if isinstance(tool.input, dict) else {}
    if tool.name == "run_powershell":
        command = str(args.get("command", ""))
        step = {
            "type": "command",
            "text": text,
            "command": command,
            "purpose": str(args.get("purpose", "")),
            "changes_system": bool(args.get("changes_system", True)),
        }
        log.info("session %s: proposes %s command: %s", session.id, "CHANGE" if step["changes_system"] else "read", command)
        return step
    if tool.name == "ask_client":
        return {"type": "ask", "text": text, "question": str(args.get("question", ""))}
    if tool.name == "finish":
        session.done = True
        session.summary = str(args.get("summary", ""))
        session.messages.append(
            {"role": "user", "content": [{"type": "tool_result", "tool_use_id": tool.id, "content": "Session closed."}]}
        )
        log.info("session %s: finished fixed=%s: %s", session.id, args.get("fixed"), session.summary)
        return {"type": "finish", "text": text, "summary": session.summary, "fixed": bool(args.get("fixed", False))}
    return {"type": "ask", "text": text, "question": "?"}


class StartBody(BaseModel):
    code: str = Field(min_length=1, max_length=20)
    problem: str = Field(min_length=1, max_length=4000)
    sysinfo: str = Field(default="", max_length=MAX_OUTPUT_CHARS)
    machine: str = Field(default="", max_length=200)


class ResultBody(BaseModel):
    approved: bool = True
    output: str = Field(default="", max_length=200000)
    exit_code: Optional[int] = None
    answer: str = Field(default="", max_length=4000)


def _record(session: Session, step: dict[str, Any]) -> dict[str, Any]:
    session.history.append({"t": time.time(), "step": step})
    session.updated = time.time()
    return {"session_id": session.id, "step": step}


@app.get("/health")
def health() -> dict[str, str]:
    return {"status": "ok"}


@app.post("/v1/sessions")
def start_session(body: StartBody, request: Request) -> dict[str, Any]:
    _prune()
    with SESSIONS_LOCK:
        if CODES.pop(body.code.strip(), None) is None:
            raise HTTPException(status_code=403, detail="invalid or used code")
        if len(STARTS) >= MAX_SESSIONS_PER_DAY:
            raise HTTPException(status_code=429, detail="daily limit reached")
        STARTS.append(time.time())
        sid = secrets.token_urlsafe(16)
        ip = request.headers.get("x-forwarded-for", request.client.host if request.client else "")
        session = Session(sid, ip, body.machine, body.problem)
        SESSIONS[sid] = session
    log.info("session %s: start from %s (%s): %s", sid, session.ip, body.machine, body.problem)
    session.messages.append(
        {
            "role": "user",
            "content": f"The client describes the problem:\n{body.problem}\n\n"
            f"Basic system information collected by the app:\n{body.sysinfo or '(none)'}",
        }
    )
    with session.lock:
        return _record(session, _ask_claude(session))


@app.post("/v1/sessions/{sid}/result")
def post_result(sid: str, body: ResultBody) -> dict[str, Any]:
    session = _session(sid)
    with session.lock:
        if session.done:
            raise HTTPException(status_code=409, detail="session finished")
        if session.pending_tool_id is None:
            content: Any = body.answer or body.output
        else:
            if not body.approved:
                result = "The client declined this command. Do not run it; propose another way or explain."
            elif body.answer:
                result = body.answer
            else:
                out = body.output
                if len(out) > MAX_OUTPUT_CHARS:
                    out = out[:MAX_OUTPUT_CHARS] + f"\n[output cut: {len(body.output)} characters in total]"
                result = f"exit code: {body.exit_code}\n{out}" if body.exit_code is not None else out
            content = [{"type": "tool_result", "tool_use_id": session.pending_tool_id, "content": result or "(no output)"}]
        session.messages.append({"role": "user", "content": content})
        session.pending_tool_id = None
        return _record(session, _ask_claude(session))


@app.post("/v1/sessions/{sid}/stop")
def stop_session(sid: str) -> dict[str, str]:
    session = SESSIONS.get(sid)
    if session is not None:
        session.done = True
        log.info("session %s: stopped by the client", sid)
    return {"status": "stopped"}


@app.post("/admin/codes")
def new_code(key: str = "") -> RedirectResponse:
    _check_admin(key)
    _prune()
    with SESSIONS_LOCK:
        code = f"{secrets.randbelow(10**6):06d}"
        while code in CODES:
            code = f"{secrets.randbelow(10**6):06d}"
        CODES[code] = time.time() + CODE_TTL
    log.info("new access code created")
    return RedirectResponse(f"/admin?key={key}&code={code}", status_code=303)


@app.get("/admin", response_class=HTMLResponse)
def admin(key: str = "", code: str = "") -> str:
    _check_admin(key)
    _prune()
    rows = []
    for s in sorted(SESSIONS.values(), key=lambda v: v.created, reverse=True):
        steps = "".join(
            f"<li><pre>{html.escape(json.dumps(h['step'], ensure_ascii=False, indent=1))}</pre></li>" for h in s.history
        )
        rows.append(
            f"<details><summary>{time.strftime('%Y-%m-%d %H:%M', time.localtime(s.created))} · "
            f"{html.escape(s.machine)} · {html.escape(s.problem[:80])} · {'done' if s.done else 'open'}</summary>"
            f"<ol>{steps}</ol></details>"
        )
    return (
        "<!doctype html><meta charset=utf-8><title>ATH Remote AI sessions</title>"
        "<body style='font-family:sans-serif;max-width:960px;margin:2em auto;color:#1B2333'>"
        f"<h1 style='color:#283246'>ATH Remote AI sessions</h1>"
        f"<form method=post action='/admin/codes?key={html.escape(key)}'><button style='font-size:1.1em;padding:.5em 1em'>"
        f"Nouveau code client</button></form>"
        + (f"<p style='font-size:2.2em;letter-spacing:.15em;color:#5582A0'><b>{html.escape(code)}</b></p>"
           f"<p>Code à usage unique, valable {CODE_TTL // 3600} h. Le client le saisit dans Assistant IA ATH.</p>" if code else "")
        + f"<p>{len(CODES)} code(s) non utilisé(s). {len(STARTS)} sessions started in the last 24 h "
        f"(limit {MAX_SESSIONS_PER_DAY}).</p>{''.join(rows) or '<p>No sessions.</p>'}</body>"
    )
