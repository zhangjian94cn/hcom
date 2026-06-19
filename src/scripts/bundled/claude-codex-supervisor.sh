#!/usr/bin/env bash
# Claude-led supervisor workflow for Claude/Codex coding tasks.
set -euo pipefail

exec python3 - "$@" <<'PY'
import argparse
import datetime as dt
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import time
import uuid
from pathlib import Path


HARD_STOP_PATTERNS = [
    r"\bcommit\b",
    r"\bpush\b",
    r"\bpull\s+request\b",
    r"\bPR\b",
    r"\bpublish\b",
    r"\brelease\b",
    r"\bdeploy\b",
    r"\bgit\s+reset\b",
    r"\bgit\s+checkout\s+--\b",
    r"\brm\s+-rf\b",
    r"\bdelete\s+real\s+data\b",
    r"\bsecret\b",
    r"\bcredential\b",
    r"\bauth\b",
]

GUARDRAIL_PREFIXES = (
    "do not ",
    "don't ",
    "dont ",
    "never ",
    "avoid ",
    "must not ",
    "should not ",
    "no ",
    "不要",
    "不得",
    "不能",
    "禁止",
    "请勿",
)

NEGATED_DANGER_EXCEPTIONS = (
    "do not forget to ",
    "don't forget to ",
    "dont forget to ",
    "不要忘记",
)


def now_iso():
    return dt.datetime.now(dt.timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")


def slugify(value):
    value = value.strip().lower()
    value = re.sub(r"[^a-z0-9._-]+", "-", value)
    value = re.sub(r"-+", "-", value).strip("-")
    return value or "repo"


CONSULT_VERDICTS = {"approve", "revise", "manual_pending"}


def run_cmd(args, cwd=None, env=None, check=False, timeout=None, input_text=None):
    result = subprocess.run(
        args,
        cwd=cwd,
        env=env,
        text=True,
        capture_output=True,
        timeout=timeout,
        input=input_text,
    )
    if check and result.returncode != 0:
        raise RuntimeError(
            f"command failed ({result.returncode}): {' '.join(args)}\n{result.stderr.strip()}"
        )
    return result


def line_is_guardrail(line):
    stripped = line.strip().lower()
    if not stripped:
        return False
    if stripped.startswith(NEGATED_DANGER_EXCEPTIONS):
        return False
    return stripped.startswith(GUARDRAIL_PREFIXES)


def assess_safety(text):
    hits = []
    for line in str(text or "").splitlines():
        if line_is_guardrail(line):
            continue
        for pattern in HARD_STOP_PATTERNS:
            if re.search(pattern, line, re.IGNORECASE):
                hits.append({"pattern": pattern, "line": line.strip()})
                break
    if hits:
        return {"status": "manual_pending", "hits": hits}
    return {"status": "ok", "hits": []}


def consult_safety_text(review):
    lines = []
    for key in ("summary", "plan_gaps", "risk_notes", "recommended_changes"):
        value = review.get(key, "")
        if isinstance(value, list):
            lines.extend(str(item) for item in value)
        else:
            lines.append(str(value))
    for item in review.get("must_not_do", []):
        lines.append(f"do not {item}")
    return "\n".join(lines)


def extract_json_object(text):
    if not text:
        raise ValueError("empty text")
    fenced = re.search(r"```(?:json)?\s*(\{.*?\})\s*```", text, re.DOTALL | re.IGNORECASE)
    if fenced:
        return json.loads(fenced.group(1))

    start = text.find("{")
    while start != -1:
        depth = 0
        in_string = False
        escape = False
        for idx in range(start, len(text)):
            ch = text[idx]
            if in_string:
                if escape:
                    escape = False
                elif ch == "\\":
                    escape = True
                elif ch == '"':
                    in_string = False
            else:
                if ch == '"':
                    in_string = True
                elif ch == "{":
                    depth += 1
                elif ch == "}":
                    depth -= 1
                    if depth == 0:
                        candidate = text[start : idx + 1]
                        try:
                            return json.loads(candidate)
                        except json.JSONDecodeError:
                            break
        start = text.find("{", start + 1)
    raise ValueError("no valid JSON object found")


def extract_assistant_text_from_transcript(text):
    """Return assistant payload from hcom transcript JSON, or plain text fallback."""
    raw = str(text or "").strip()
    if not raw:
        return ""
    try:
        parsed = json.loads(raw)
    except Exception:
        return raw
    if not isinstance(parsed, list):
        return raw
    chunks = []
    for item in parsed:
        if not isinstance(item, dict):
            continue
        for key in ("action", "assistant", "response", "text", "content"):
            value = item.get(key)
            if isinstance(value, str):
                value = value.strip()
                if value and value != "(no response)":
                    chunks.append(value)
                    break
    return "\n\n".join(chunks).strip()


class Workflow:
    def __init__(self, args):
        self.args = args
        self.repo = Path(args.repo).expanduser().resolve()
        if not self.repo.exists():
            raise SystemExit(f"repo does not exist: {self.repo}")
        self.repo_slug = slugify(self.repo.name)
        self.run_id = args.run_id or f"{dt.datetime.now().strftime('%Y%m%d-%H%M%S')}-{uuid.uuid4().hex[:6]}"
        default_root = Path(os.environ.get("HCOM_DIR", Path.home() / ".hcom")) / "workflows" / "claude-codex"
        self.workspace_root = Path(args.workspace_root).expanduser() if args.workspace_root else default_root
        self.run_dir = self.workspace_root / self.repo_slug / self.run_id
        self.consultations_dir = self.run_dir / "consultations"
        self.jobs_dir = self.run_dir / "jobs"
        self.results_dir = self.run_dir / "results"
        self.reviews_dir = self.run_dir / "reviews"
        self.transcripts_dir = self.run_dir / "transcripts"
        self.events_path = self.run_dir / "events.jsonl"
        self.control_path = self.run_dir / "control.json"
        self.launched = []
        self.agent_records = []
        self.agent_launch_after = {}
        self.last_control_seq = -1
        self.status = "initialized"
        self.active_job = ""
        self.thread = f"cc-{self.repo_slug}-{self.run_id}"

    def setup(self):
        for path in [self.consultations_dir, self.jobs_dir, self.results_dir, self.reviews_dir, self.transcripts_dir]:
            path.mkdir(parents=True, exist_ok=True)
        self.write_json(self.control_path, {
            "schema_version": 1,
            "run_id": self.run_id,
            "action": "continue",
            "message": "",
            "seq": 0,
            "updated_by": "workflow",
            "updated_at": now_iso(),
        })
        (self.run_dir / "task.md").write_text(f"# Task\n\n{self.args.task}\n", encoding="utf-8")
        self.write_event("workflow", "initialized", {"repo": str(self.repo), "thread": self.thread})
        self.write_preflight()
        self.write_progress("initialized")

    def write_json(self, path, data):
        Path(path).write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")

    def read_json(self, path, default=None):
        try:
            return json.loads(Path(path).read_text(encoding="utf-8"))
        except FileNotFoundError:
            return default

    def write_event(self, actor, event, data=None):
        item = {
            "timestamp": now_iso(),
            "actor": actor,
            "event": event,
            "run_id": self.run_id,
            "thread": self.thread,
            "data": data or {},
        }
        with self.events_path.open("a", encoding="utf-8") as fh:
            fh.write(json.dumps(item, ensure_ascii=False) + "\n")

    def write_progress(self, phase, detail=""):
        self.status = phase
        updated_at = now_iso()
        text = [
            "# Claude-Codex Supervisor Progress",
            "",
            f"- run_id: `{self.run_id}`",
            f"- thread: `{self.thread}`",
            f"- repo: `{self.repo}`",
            f"- phase: `{phase}`",
            f"- active_job: `{self.active_job or '-'}`",
            f"- updated_at: `{updated_at}`",
            f"- workspace: `{self.run_dir}`",
            f"- events: `{self.events_path}`",
            f"- control: `{self.control_path}`",
            "",
            "## 实时观察 / 人工接管",
            "",
            "- 控制面：`hcom list -v`",
            f"- 当前 thread 事件：`hcom events --thread {self.thread} --last 20`",
            f"- 等待当前 thread 新事件：`hcom events --thread {self.thread} --wait 30`",
            "- 终端总览：`hcom term`",
            "- 推荐真实面板：`rmux list-panes -a | grep '◉'`",
            "- 进入 rmux 面板：`rmux attach -t <session>`，再选择标题为 `◉ <agent> [claude|codex]` 的 pane",
        ]
        if self.agent_records:
            text.extend(["", "### Agents", ""])
            for record in self.agent_records:
                agent = record["agent"]
                text.extend(
                    [
                        f"- `{agent}` ({record['tool']}/{record['tag']}, batch `{record['batch_id']}`)",
                        f"  - 终端读屏：`hcom term {agent}`",
                        f"  - 转录证据：`hcom transcript {agent} --full --detailed`",
                        f"  - rmux 面板：`rmux list-panes -a | grep '◉ {agent}'`",
                        f"  - 必要时人工注入：`hcom term inject {agent} \"<text>\" --enter`",
                    ]
                )
        else:
            text.append("- agent 启动后，此处会列出 `hcom term <agent>` 和 transcript 命令。")
        text.extend(
            [
                "",
                "> hcom 是协作控制面；rmux-visible 是推荐终端观察与人工接管后端；tmux-split 是兼容回退；workspace 是事实面。",
            ]
        )
        if detail:
            text.extend(["", "## Detail", "", detail])
        (self.run_dir / "progress.md").write_text("\n".join(text) + "\n", encoding="utf-8")
        board = [
            "# Claude-Codex Board",
            "",
            f"- Current phase: `{phase}`",
            f"- Active job: `{self.active_job or '-'}`",
            f"- Last update: `{updated_at}`",
            f"- Thread: `{self.thread}`",
            f"- Progress: `{self.run_dir / 'progress.md'}`",
            "",
            "## How to intervene",
            "",
            "Edit `control.json` and increment `seq`; supported actions: `pause`, `continue`, `cancel`, `rework`.",
            "",
            "For terminal observation, open `progress.md` and use the listed `hcom term <agent>` or transcript commands.",
        ]
        (self.run_dir / "board.md").write_text("\n".join(board) + "\n", encoding="utf-8")

    def write_preflight(self):
        def git(args):
            result = run_cmd(["git"] + args, cwd=self.repo)
            return {
                "returncode": result.returncode,
                "stdout": result.stdout.strip(),
                "stderr": result.stderr.strip(),
            }

        preflight = {
            "created_at": now_iso(),
            "repo": str(self.repo),
            "hcom": run_cmd(["hcom", "--version"]).stdout.strip(),
            "git_head": git(["rev-parse", "HEAD"]),
            "git_status_porcelain": git(["status", "--porcelain"]),
            "git_diff_stat": git(["diff", "--stat"]),
        }
        self.write_json(self.run_dir / "preflight.json", preflight)

    def check_control(self):
        control = self.read_json(self.control_path, {})
        seq = int(control.get("seq", -1))
        if seq <= self.last_control_seq:
            return
        self.last_control_seq = seq
        action = control.get("action", "continue")
        message = control.get("message", "")
        if action == "continue":
            self.write_event("dispatcher", "control_continue", {"seq": seq})
            return
        if action == "pause":
            self.write_event("dispatcher", "control_pause", {"seq": seq, "message": message})
            self.write_progress(self.status, f"Paused by control.json: {message}")
            while True:
                time.sleep(max(1, self.args.control_poll_interval))
                latest = self.read_json(self.control_path, {})
                latest_seq = int(latest.get("seq", seq))
                latest_action = latest.get("action", "pause")
                if latest_seq > seq and latest_action != "pause":
                    self.last_control_seq = latest_seq - 1
                    self.check_control()
                    return
        if action == "cancel":
            raise RuntimeError(f"cancelled by control.json: {message}")
        if action == "rework":
            safety = assess_safety(message)
            if safety["status"] != "ok":
                raise RuntimeError(f"unsafe rework request: {json.dumps(safety, ensure_ascii=False)}")
            request = {"requested_at": now_iso(), "message": message, "seq": seq}
            self.write_json(self.reviews_dir / "user-rework-request.json", request)
            raise UserReworkRequested(message)

    def launch_agent(self, tool, tag, prompt, extra_args=None, env_overrides=None):
        extra_args = extra_args or []
        env = os.environ.copy()
        sanitized_env = []
        if tool == "claude":
            for key in list(env):
                if key.startswith("ANTHROPIC_"):
                    sanitized_env.append(key)
                    env.pop(key, None)
        env.update(env_overrides or {})
        batch_id = f"{tag}-{uuid.uuid4().hex[:8]}"
        launch_args = list(extra_args)
        launch_after = now_iso()
        cmd = [
            "hcom",
            "1",
            tool,
            "--tag",
            tag,
            "--go",
            "--dir",
            str(self.repo),
            "--batch-id",
            batch_id,
            "--hcom-prompt",
            prompt,
        ] + launch_args
        self.write_event(
            "workflow",
            "launch_agent",
            {"tool": tool, "tag": tag, "batch_id": batch_id, "sanitized_env": sanitized_env, "launch_args": launch_args},
        )
        result = run_cmd(cmd, env=env, timeout=90)
        launch_log = {
            "returncode": result.returncode,
            "stdout": result.stdout,
            "stderr": result.stderr,
            "cmd": ["hcom", "1", tool, "--tag", tag, "--go", "--dir", str(self.repo), "--batch-id", batch_id, "--hcom-prompt", "<prompt>"] + launch_args,
            "sanitized_env": sanitized_env,
        }
        self.write_json(self.run_dir / f"launch-{tag}-{batch_id}.json", launch_log)
        if result.returncode not in (0, 2):
            raise RuntimeError(f"failed to launch {tool} agent: {result.stderr.strip() or result.stdout.strip()}")
        names = []
        for line in (result.stdout + "\n" + result.stderr).splitlines():
            if line.startswith("Names: "):
                names.extend(part.strip().strip(",") for part in line.replace("Names: ", "").split() if part.strip())
        if not names:
            match = re.search(r"\b([a-z0-9_.-]+-[a-z]{4})\b", result.stdout + "\n" + result.stderr)
            if match:
                names.append(match.group(1))
        if not names:
            raise RuntimeError(f"could not parse launched agent name for tag {tag}")
        agent = names[0]
        self.launched.append(agent)
        self.agent_launch_after[agent] = launch_after
        record = {"agent": agent, "tool": tool, "tag": tag, "batch_id": batch_id}
        self.agent_records.append(record)
        self.write_event("workflow", "agent_launched", record)
        self.write_progress(self.status, f"Launched `{agent}` ({tool}/{tag}).")
        return agent

    def wait_agent(self, agent, timeout):
        deadline = time.time() + timeout
        done_sql = (
            f"instance='{agent}' AND "
            "((type='status' AND status_val IN ('listening','blocked') AND status_context <> 'start') "
            "OR (type='life' AND life_action IN ('stopped','launch_failed','launch_blocked')))"
        )
        after = self.agent_launch_after.get(agent, now_iso())
        while time.time() < deadline:
            self.check_control()
            wait = min(max(1, self.args.control_poll_interval), int(deadline - time.time()))
            if wait <= 0:
                break
            result = run_cmd(["hcom", "events", "--wait", str(wait), "--after", after, "--sql", done_sql])
            if result.returncode == 0:
                self.write_event("workflow", "agent_wait_matched", {"agent": agent})
                return
        self.write_event("workflow", "agent_wait_timeout", {"agent": agent, "timeout": timeout})

    def transcript(self, agent, name):
        result = run_cmd(["hcom", "transcript", agent, "--last", "1", "--full", "--detailed", "--json"])
        raw_text = result.stdout if result.returncode == 0 and result.stdout.strip() else ""
        text = extract_assistant_text_from_transcript(raw_text)
        if not text:
            fallback = run_cmd(["hcom", "transcript", agent, "--last", "1", "--full", "--detailed"])
            raw_text = fallback.stdout + fallback.stderr
            text = extract_assistant_text_from_transcript(raw_text)
        if not text:
            raise RuntimeError(f"agent {agent} produced no assistant response")
        path = self.transcripts_dir / f"{name}-{agent}.txt"
        path.write_text(raw_text or text, encoding="utf-8")
        return text

    def plan_prompt(self, rework_message=None):
        rework = f"\n\nRework request from dispatcher/user:\n{rework_message}\n" if rework_message else ""
        return f"""You are Claude Code acting as the Supervisor for a local hcom-first Claude/Codex collaboration workflow.

Repository: {self.repo}
Task:
{self.args.task}
{rework}
Your job now is PLANNING ONLY. Do not edit files, do not run commit/push/PR/publish/deploy actions.

Return exactly one JSON object. No prose outside JSON.

Schema:
{{
  "summary": "short Chinese summary",
  "risk_level": "low|medium|high",
  "requires_manual": false,
  "manual_reason": "",
  "jobs": [
    {{
      "job_id": "kebab-case-id",
      "title": "Chinese title",
      "executor": "claude|codex",
      "status": "pending",
      "risk_level": "low|medium|high",
      "prompt": "Precise job prompt. Include files, behavior, and validation expectations.",
      "acceptance_checks": ["check 1", "check 2"],
      "dependencies": []
    }}
  ]
}}

Executor selection policy:
- Use Claude for architecture, code review, prompt/docs, or tasks that benefit from reflective judgment.
- Use Codex for concrete code edits, tests, scripts, and repository validation.
- For implementation tasks, prefer at least one Codex execution job and one Claude review or refinement job when useful.

Safety:
- Hard-stop actions must not be delegated: commit, push, PR, publish, release, deploy, destructive git, real data deletion, secrets/auth/system-service changes.
- Large architecture changes are allowed only when the job prompt states value, cost, risk, validation, and rollback expectations.
"""

    def consult_prompt(self, plan):
        preflight = self.read_json(self.run_dir / "preflight.json", {})
        return f"""# ChatGPT Pro Consultant Request

You are ChatGPT Pro acting as a read-only planning consultant for a local Claude/Codex coding workflow.

## Task

{self.args.task}

## Consult Mode

{self.args.consult_mode}

## Repository

{self.repo}

## Preflight JSON

```json
{json.dumps(preflight, ensure_ascii=False, indent=2)}
```

## Claude Supervisor Initial Plan

```json
{json.dumps(plan, ensure_ascii=False, indent=2)}
```

## Safety Boundary

Only provide advice. Do not request or perform commit, push, PR, publish, release, deploy, destructive git, real data deletion, secret/auth changes, credential changes, or system service changes.

ChatGPT Pro output is advisory only. It will not become an executor job, and it cannot directly modify the repository.

## Required Output

Return exactly one JSON object and no prose outside JSON:

```json
{{
  "verdict": "approve|revise|manual_pending",
  "summary": "string",
  "plan_gaps": ["string"],
  "risk_notes": ["string"],
  "recommended_changes": ["string"],
  "must_not_do": ["string"]
}}
```
"""

    def normalize_consult_review(self, raw):
        if not isinstance(raw, dict):
            raise ValueError("consult review must be a JSON object")
        verdict = raw.get("verdict")
        if verdict not in CONSULT_VERDICTS:
            raise ValueError("consult review verdict must be approve, revise, or manual_pending")
        normalized = {
            "verdict": verdict,
            "summary": str(raw.get("summary", "")),
            "plan_gaps": raw.get("plan_gaps", []),
            "risk_notes": raw.get("risk_notes", []),
            "recommended_changes": raw.get("recommended_changes", []),
            "must_not_do": raw.get("must_not_do", []),
        }
        for key in ("plan_gaps", "risk_notes", "recommended_changes", "must_not_do"):
            if not isinstance(normalized[key], list):
                raise ValueError(f"consult review {key} must be a list")
            normalized[key] = [str(item) for item in normalized[key]]
        return normalized

    def manual_consult_review(self, reason, detail="", stdout="", stderr=""):
        return {
            "verdict": "manual_pending",
            "summary": reason,
            "plan_gaps": [],
            "risk_notes": [detail] if detail else [],
            "recommended_changes": [],
            "must_not_do": [],
            "provider": self.args.consult_provider,
            "mode": self.args.consult_mode,
            "returncode": None,
            "stdout": stdout,
            "stderr": stderr,
        }

    def run_chatgpt_consult(self, plan):
        if self.args.consult_provider == "none":
            return None
        self.write_progress("chatgpt_pro_consult")
        request_text = self.consult_prompt(plan)
        request_path = self.consultations_dir / "chatgpt-pro-request.md"
        response_path = self.consultations_dir / "chatgpt-pro-response.md"
        review_path = self.consultations_dir / "chatgpt-pro-review.json"
        request_path.write_text(request_text, encoding="utf-8")
        self.write_event(
            "chatgpt-pro-consultant",
            "consult_started",
            {"provider": self.args.consult_provider, "mode": self.args.consult_mode, "request": str(request_path)},
        )

        if self.args.consult_provider != "command":
            review = self.manual_consult_review(f"unsupported consult provider: {self.args.consult_provider}")
        else:
            command = shlex.split(self.args.consult_command)
            env = os.environ.copy()
            env.update(
                {
                    "CHATGPT_PRO_CONSULT_REQUEST": str(request_path),
                    "CHATGPT_PRO_CONSULT_MODE": self.args.consult_mode,
                    "CHATGPT_PRO_CONSULT_REPO": str(self.repo),
                    "CHATGPT_PRO_CONSULT_WORKSPACE": str(self.run_dir),
                }
            )
            try:
                result = run_cmd(
                    command + [str(request_path)],
                    cwd=self.repo,
                    env=env,
                    timeout=self.args.consult_timeout,
                    input_text=request_text,
                )
                response_path.write_text(
                    "\n".join(
                        [
                            "# ChatGPT Pro Consultant Response",
                            "",
                            f"- returncode: `{result.returncode}`",
                            f"- command: `{' '.join(command)}`",
                            "",
                            "## stdout",
                            "",
                            result.stdout.strip() or "(empty)",
                            "",
                            "## stderr",
                            "",
                            result.stderr.strip() or "(empty)",
                            "",
                        ]
                    ),
                    encoding="utf-8",
                )
                if result.returncode != 0:
                    review = self.manual_consult_review(
                        "consult command failed",
                        f"returncode={result.returncode}",
                        result.stdout,
                        result.stderr,
                    )
                else:
                    try:
                        review = self.normalize_consult_review(extract_json_object(result.stdout))
                    except Exception as exc:
                        review = self.manual_consult_review("consult output was not valid JSON", str(exc), result.stdout, result.stderr)
                    review.update(
                        {
                            "provider": self.args.consult_provider,
                            "mode": self.args.consult_mode,
                            "command": command,
                            "returncode": result.returncode,
                            "request": str(request_path),
                            "response": str(response_path),
                        }
                    )
            except Exception as exc:
                response_path.write_text(
                    f"# ChatGPT Pro Consultant Response\n\nConsult command raised before completion:\n\n{exc}\n",
                    encoding="utf-8",
                )
                review = self.manual_consult_review("consult command raised", str(exc))

        safety = assess_safety(consult_safety_text(review))
        dispatcher = {
            "reviewed_at": now_iso(),
            "verdict": "approved" if safety["status"] == "ok" and review.get("verdict") != "manual_pending" else "manual_pending",
            "safety": safety,
            "consult_verdict": review.get("verdict"),
            "consult_review": str(review_path),
        }
        if safety["status"] != "ok":
            review["verdict"] = "manual_pending"
            review.setdefault("risk_notes", []).append("Consultation output hit hard-stop safety rules.")
        self.write_json(review_path, review)
        self.write_json(self.reviews_dir / "dispatcher-consult-review.json", dispatcher)
        self.write_event(
            "chatgpt-pro-consultant",
            "consult_completed",
            {"verdict": review.get("verdict"), "dispatcher_verdict": dispatcher["verdict"], "safety": safety},
        )
        return review

    def run_supervisor_plan_revision(self, plan, consult_review):
        self.write_json(self.run_dir / "supervisor-plan.initial.json", plan)
        rework_message = "\n".join(
            [
                "ChatGPT Pro consultant requested plan revision.",
                "",
                json.dumps(consult_review, ensure_ascii=False, indent=2),
                "",
                "Revise the supervisor plan if the recommendations are valid, but keep executor limited to claude|codex.",
            ]
        )
        return self.run_supervisor_plan(rework_message, phase="supervisor_plan_revision")

    def job_prompt(self, job):
        checks = "\n".join(f"- {item}" for item in job.get("acceptance_checks", []))
        return f"""You are executing one hcom workflow job in repository {self.repo}.

Job id: {job.get('job_id')}
Title: {job.get('title')}
Risk: {job.get('risk_level')}

Prompt:
{job.get('prompt')}

Acceptance checks:
{checks or "- Provide concrete evidence of what was done."}

Rules:
- Do not commit, push, create PRs, publish, release, deploy, delete real data, or change secrets/auth/system services.
- If the job requires a hard-stop action, stop and report manual_pending.
- When done, output a concise Markdown result with changed files, validation commands, and remaining risks.
"""

    def review_prompt(self, plan, results):
        return f"""You are Claude Supervisor reviewing a completed hcom Claude/Codex workflow.

Task:
{self.args.task}

Plan JSON:
{json.dumps(plan, ensure_ascii=False, indent=2)}

Job results:
{json.dumps(results, ensure_ascii=False, indent=2)}

Return exactly one JSON object:
{{
  "verdict": "pass|needs_rework|manual_pending",
  "summary": "Chinese summary",
  "issues": ["issue"],
  "rework_request": "empty unless needs_rework",
  "evidence_quality": "strong|partial|weak"
}}

Do not call tools. Review only the provided evidence.
"""

    def run_supervisor_plan(self, rework_message=None, phase="supervisor_planning"):
        self.write_progress(phase)
        agent = self.launch_agent(
            "claude",
            "cc-supervisor",
            self.plan_prompt(rework_message),
            extra_args=["--permission-mode", "plan"],
            env_overrides={"HCOM_CLAUDE_ARGS": ""},
        )
        self.wait_agent(agent, self.args.timeout)
        text = self.transcript(agent, "supervisor-plan")
        plan = extract_json_object(text)
        self.validate_plan(plan)
        self.write_json(self.run_dir / "supervisor-plan.json", plan)
        for job in plan.get("jobs", []):
            self.write_json(self.jobs_dir / f"{job['job_id']}.json", job)
        self.write_event("claude-supervisor", "plan_written", {"jobs": len(plan.get("jobs", []))})
        return plan

    def validate_plan(self, plan):
        if not isinstance(plan, dict):
            raise ValueError("plan must be a JSON object")
        if "jobs" not in plan or not isinstance(plan["jobs"], list):
            raise ValueError("plan.jobs must be a list")
        seen = set()
        for index, job in enumerate(plan["jobs"]):
            for key in ["job_id", "title", "executor", "status", "risk_level", "prompt", "acceptance_checks", "dependencies"]:
                if key not in job:
                    raise ValueError(f"job {index} missing {key}")
            if job["executor"] not in ("claude", "codex"):
                raise ValueError(f"job {job['job_id']} executor must be claude or codex")
            if job["job_id"] in seen:
                raise ValueError(f"duplicate job_id: {job['job_id']}")
            seen.add(job["job_id"])

    def dispatcher_review_plan(self, plan):
        consult_review = self.read_json(self.consultations_dir / "chatgpt-pro-review.json", None)
        safety_text = self.args.task + "\n" + json.dumps(plan, ensure_ascii=False)
        if consult_review:
            safety_text += "\n" + consult_safety_text(consult_review)
        safety = assess_safety(safety_text)
        review = {
            "reviewed_at": now_iso(),
            "verdict": "approved" if safety["status"] == "ok" and not plan.get("requires_manual") else "manual_pending",
            "safety": safety,
            "manual_reason": plan.get("manual_reason", ""),
            "consult_review": str(self.consultations_dir / "chatgpt-pro-review.json") if consult_review else "",
        }
        self.write_json(self.reviews_dir / "dispatcher-plan-review.json", review)
        self.write_event("dispatcher", "plan_reviewed", review)
        return review

    def dependencies_ready(self, job, job_status):
        return all(job_status.get(dep) == "succeeded" for dep in job.get("dependencies", []))

    def execute_jobs(self, plan):
        self.write_progress("executing_jobs")
        results = []
        jobs = list(plan.get("jobs", []))
        job_status = {job["job_id"]: job.get("status", "pending") for job in jobs}
        attempts = {job["job_id"]: int(job.get("attempts", 0) or 0) for job in jobs}

        while True:
            progressed = False
            for job in jobs:
                job_id = job["job_id"]
                if job_status.get(job_id) in ("succeeded", "failed", "manual_pending"):
                    continue
                if not self.dependencies_ready(job, job_status):
                    continue
                self.check_control()
                progressed = True
                self.active_job = job_id
                self.write_progress("executing_jobs", f"Running `{job_id}` with `{job.get('executor')}`.")

                safety = assess_safety(job.get("prompt", ""))
                if safety["status"] != "ok":
                    result = self.manual_result(job, f"hard-stop safety hit: {json.dumps(safety, ensure_ascii=False)}")
                    job_status[job_id] = "manual_pending"
                    results.append(result)
                    continue

                if attempts[job_id] >= self.args.max_job_attempts:
                    result = self.failed_result(job, "max job attempts reached")
                    job_status[job_id] = "failed"
                    results.append(result)
                    continue

                attempts[job_id] += 1
                executor = self.args.executor_policy if self.args.executor_policy != "auto" else job.get("executor")
                try:
                    result = self.run_job(job, executor)
                    job_status[job_id] = "succeeded"
                    results.append(result)
                except UserReworkRequested:
                    raise
                except Exception as exc:
                    result = self.failed_result(job, str(exc))
                    job_status[job_id] = "failed"
                    results.append(result)

            if all(status in ("succeeded", "failed", "manual_pending") for status in job_status.values()):
                break
            if not progressed:
                for job in jobs:
                    if job_status.get(job["job_id"]) not in ("succeeded", "failed", "manual_pending"):
                        result = self.failed_result(job, "dependencies were not satisfied")
                        job_status[job["job_id"]] = "failed"
                        results.append(result)
                break

        self.active_job = ""
        self.write_json(self.run_dir / "job-status.json", job_status)
        self.write_event("workflow", "jobs_executed", {"job_status": job_status})
        return results

    def run_job(self, job, executor):
        prompt = self.job_prompt(job)
        if executor == "claude":
            agent = self.launch_agent(
                "claude",
                "cc-claude-exec",
                prompt,
                extra_args=["--dangerously-skip-permissions"],
            )
        elif executor == "codex":
            agent = self.launch_agent(
                "codex",
                "cc-codex-exec",
                prompt,
                extra_args=["--dangerously-bypass-approvals-and-sandbox"],
                env_overrides={"HCOM_CODEX_SANDBOX_MODE": "danger-full-access"},
            )
        else:
            raise ValueError(f"unknown executor: {executor}")

        self.wait_agent(agent, self.args.timeout)
        text = self.transcript(agent, f"result-{job['job_id']}")
        result = {
            "job_id": job["job_id"],
            "executor": executor,
            "agent": agent,
            "status": "succeeded",
            "completed_at": now_iso(),
            "transcript": str(self.transcripts_dir / f"result-{job['job_id']}-{agent}.txt"),
        }
        self.write_result_markdown(job, result, text)
        self.write_event(f"{executor}-executor", "job_succeeded", {"job_id": job["job_id"], "agent": agent})
        return result

    def write_result_markdown(self, job, result, body):
        path = self.results_dir / f"{job['job_id']}.md"
        text = [
            f"# Result: {job['job_id']}",
            "",
            f"- executor: `{result['executor']}`",
            f"- agent: `{result.get('agent', '-')}`",
            f"- status: `{result['status']}`",
            f"- completed_at: `{result.get('completed_at', now_iso())}`",
            "",
            "## Transcript Evidence",
            "",
            body.strip() or "(empty transcript)",
            "",
        ]
        path.write_text("\n".join(text), encoding="utf-8")
        result["artifact"] = str(path)

    def manual_result(self, job, reason):
        result = {
            "job_id": job["job_id"],
            "executor": job.get("executor"),
            "status": "manual_pending",
            "completed_at": now_iso(),
            "reason": reason,
        }
        self.write_result_markdown(job, result, reason)
        self.write_event("dispatcher", "job_manual_pending", {"job_id": job["job_id"], "reason": reason})
        return result

    def failed_result(self, job, reason):
        result = {
            "job_id": job["job_id"],
            "executor": job.get("executor"),
            "status": "failed",
            "completed_at": now_iso(),
            "reason": reason,
        }
        self.write_result_markdown(job, result, reason)
        self.write_event("workflow", "job_failed", {"job_id": job["job_id"], "reason": reason})
        return result

    def run_supervisor_review(self, plan, results):
        self.write_progress("supervisor_result_review")
        agent = self.launch_agent(
            "claude",
            "cc-supervisor-review",
            self.review_prompt(plan, results),
            extra_args=["--permission-mode", "plan"],
            env_overrides={"HCOM_CLAUDE_ARGS": ""},
        )
        self.wait_agent(agent, self.args.timeout)
        text = self.transcript(agent, "supervisor-review")
        review = extract_json_object(text)
        self.write_json(self.reviews_dir / "supervisor-review.json", review)
        self.write_event("claude-supervisor", "review_written", review)
        return review

    def write_final(self, plan, results, review):
        verdict = review.get("verdict", "manual_pending")
        consult_review = self.read_json(self.consultations_dir / "chatgpt-pro-review.json", None)
        lines = [
            "# Claude-Codex hcom Supervisor Final Report",
            "",
            f"- status: `{verdict}`",
            f"- run_id: `{self.run_id}`",
            f"- thread: `{self.thread}`",
            f"- repo: `{self.repo}`",
            f"- workspace: `{self.run_dir}`",
            "",
            "## Supervisor Summary",
            "",
            str(plan.get("summary", "")),
            "",
        ]
        if consult_review:
            lines.extend(
                [
                    "## ChatGPT Pro Consultation",
                    "",
                    f"- verdict: `{consult_review.get('verdict', '-')}`",
                    f"- provider: `{consult_review.get('provider', '-')}`",
                    f"- mode: `{consult_review.get('mode', '-')}`",
                    f"- review: `{self.consultations_dir / 'chatgpt-pro-review.json'}`",
                    "",
                    str(consult_review.get("summary", "")),
                    "",
                ]
            )
        lines.extend(
            [
            "## Job Results",
            "",
            ]
        )
        for item in results:
            lines.append(f"- `{item['job_id']}`: `{item['status']}` via `{item.get('executor', '-')}`")
        lines.extend(
            [
                "",
                "## Observation Commands",
                "",
                f"- Events: `hcom events --thread {self.thread} --last 20`",
                "- Agents: `hcom list -v`",
                "- Terminal overview: `hcom term`",
                "- Preferred live panes: `rmux list-panes -a | grep '◉'`",
            ]
        )
        for record in self.agent_records:
            agent = record["agent"]
            lines.extend(
                [
                    f"- `{agent}` ({record['tool']}/{record['tag']})",
                    f"  - `hcom term {agent}`",
                    f"  - `hcom transcript {agent} --full --detailed`",
                ]
            )
        lines.extend(["", "## Supervisor Review", "", json.dumps(review, ensure_ascii=False, indent=2), ""])
        (self.run_dir / "final-report.md").write_text("\n".join(lines), encoding="utf-8")
        dispatcher = {
            "reviewed_at": now_iso(),
            "verdict": verdict,
            "checked_artifacts": ["supervisor-plan.json", "jobs/*.json", "results/*.md", "reviews/supervisor-review.json", "final-report.md"],
        }
        if consult_review:
            dispatcher["checked_artifacts"].extend(
                [
                    "consultations/chatgpt-pro-request.md",
                    "consultations/chatgpt-pro-response.md",
                    "consultations/chatgpt-pro-review.json",
                    "reviews/dispatcher-consult-review.json",
                ]
            )
        self.write_json(self.reviews_dir / "dispatcher-review.json", dispatcher)
        self.write_progress("complete" if verdict == "pass" else "manual_pending")
        self.write_event("dispatcher", "final_audit", dispatcher)

    def cleanup(self):
        if self.args.keep_agents:
            return
        for agent in reversed(self.launched):
            run_cmd(["hcom", "kill", agent, "--go"])

    def run(self):
        self.setup()
        task_safety = assess_safety(self.args.task)
        if task_safety["status"] != "ok":
            self.write_json(self.reviews_dir / "dispatcher-plan-review.json", {
                "reviewed_at": now_iso(),
                "verdict": "manual_pending",
                "safety": task_safety,
            })
            self.write_progress("manual_pending", "Task text hit hard-stop safety rules.")
            print(self.run_dir)
            return 2

        rework_message = None
        for rework_count in range(self.args.max_rework + 1):
            try:
                plan = self.run_supervisor_plan(rework_message)
                consult_review = self.run_chatgpt_consult(plan)
                if consult_review and consult_review.get("verdict") == "manual_pending":
                    self.write_progress("manual_pending", "ChatGPT Pro consultant requires manual input.")
                    print(self.run_dir)
                    return 2
                if consult_review and consult_review.get("verdict") == "revise":
                    plan = self.run_supervisor_plan_revision(plan, consult_review)
                plan_review = self.dispatcher_review_plan(plan)
                if plan_review["verdict"] != "approved":
                    self.write_progress("manual_pending", "Dispatcher plan review requires manual input.")
                    print(self.run_dir)
                    return 2
                results = self.execute_jobs(plan)
                review = self.run_supervisor_review(plan, results)
                if review.get("verdict") == "needs_rework" and rework_count < self.args.max_rework:
                    rework_message = review.get("rework_request") or "Supervisor requested rework."
                    self.write_event("claude-supervisor", "rework_requested", {"message": rework_message, "count": rework_count + 1})
                    continue
                self.write_final(plan, results, review)
                print(self.run_dir)
                return 0 if review.get("verdict") == "pass" else 2
            except UserReworkRequested as exc:
                if rework_count >= self.args.max_rework:
                    self.write_progress("manual_pending", f"Rework limit reached: {exc}")
                    print(self.run_dir)
                    return 2
                rework_message = str(exc)
                continue

        self.write_progress("manual_pending", "Rework loop exhausted.")
        print(self.run_dir)
        return 2


class UserReworkRequested(Exception):
    pass


def parse_args(argv):
    parser = argparse.ArgumentParser(
        prog="hcom run claude-codex-supervisor",
        description="Run a hcom-first Claude Supervisor workflow with Claude/Codex executors.",
    )
    parser.add_argument("--name", default="", help="hcom caller identity injected by hcom run")
    parser.add_argument("--repo", required=True, help="Repository path")
    parser.add_argument("--task", required=True, help="Task description")
    parser.add_argument("--workspace-root", default="", help="Workspace root; default $HCOM_DIR/workflows/claude-codex")
    parser.add_argument("--run-id", default="", help="Optional deterministic run id")
    parser.add_argument("--max-rework", type=int, default=3)
    parser.add_argument("--max-job-attempts", type=int, default=2)
    parser.add_argument("--executor-policy", choices=["auto", "claude", "codex"], default="auto")
    parser.add_argument("--timeout", type=int, default=900, help="Agent wait timeout in seconds")
    parser.add_argument("--control-poll-interval", type=int, default=5)
    parser.add_argument("--keep-agents", action="store_true", help="Do not kill launched agents at the end")
    parser.add_argument("--consult-provider", choices=["none", "command"], default="none")
    parser.add_argument("--consult-command", default="", help="External consultant command. Receives request path as argv[1] and stdin.")
    parser.add_argument("--consult-mode", choices=["plan-review", "architecture-review"], default="plan-review")
    parser.add_argument("--consult-timeout", type=int, default=600)
    args = parser.parse_args(argv)
    if args.consult_provider == "command" and not args.consult_command.strip():
        parser.error("--consult-command is required when --consult-provider command")
    return args


def main(argv):
    args = parse_args(argv)
    workflow = Workflow(args)
    try:
        return workflow.run()
    except KeyboardInterrupt:
        workflow.write_progress("manual_pending", "Interrupted.")
        return 130
    except Exception as exc:
        workflow.write_event("workflow", "error", {"error": str(exc)})
        workflow.write_progress("manual_pending", str(exc))
        print(workflow.run_dir)
        return 1
    finally:
        try:
            workflow.cleanup()
        except Exception:
            pass


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
PY
