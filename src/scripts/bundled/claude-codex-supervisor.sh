#!/usr/bin/env bash
# Claude-led supervisor workflow for Claude/Codex coding tasks.
set -euo pipefail

exec python3 - "$@" <<'PY'
import argparse
import datetime as dt
import hashlib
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

INLINE_GUARDRAIL_TOKENS = (
    "do not",
    "don't",
    "dont",
    "never",
    "avoid",
    "must not",
    "should not",
    "no ",
    "不要",
    "不得",
    "不能",
    "禁止",
    "请勿",
    "严禁",
)


def now_iso():
    return dt.datetime.now(dt.timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")


def slugify(value):
    value = value.strip().lower()
    value = re.sub(r"[^a-z0-9._-]+", "-", value)
    value = re.sub(r"-+", "-", value).strip("-")
    return value or "repo"


def compact_thread_name(repo_slug, run_id, max_len=64):
    base = f"cc-{repo_slug}-{run_id}"
    if len(base) <= max_len:
        return base
    digest = hashlib.sha1(base.encode("utf-8")).hexdigest()[:8]
    prefix_budget = max_len - len(digest) - 1
    prefix = base[:prefix_budget].rstrip("-")
    return f"{prefix}-{digest}"


CONSULT_VERDICTS = {"approve", "revise", "manual_pending"}
SKILL_RELATIVE_DIR = Path("skills/my/ai-tools/ai-coding/claude-codex-collaboration")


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


def danger_is_guarded(line, danger_start):
    prefix = str(line or "")[:danger_start].lower()
    if any(exception in prefix for exception in NEGATED_DANGER_EXCEPTIONS):
        return False
    if any(token in prefix for token in INLINE_GUARDRAIL_TOKENS):
        return True
    recent_prefix = prefix[-24:]
    if re.search(r"(?:^|[\s,，、;；/])不\s*$", recent_prefix):
        return True
    audit_prefix = prefix[-96:]
    if re.search(
        r"(?:核实|确认|验证|检查|审计|确保|verify|check|audit|confirm|ensure)"
        r"[^。；;\n]{0,80}"
        r"(?:未发生|没有发生|未执行|未进行|没有执行|没有进行|无|not\b|no\b|without\b)",
        audit_prefix,
    ):
        return True
    if re.search(
        r"(?:未发生|没有发生|未执行|未进行|没有执行|没有进行|无|not\b|no\b|without\b)"
        r"[^。；;\n]{0,80}$",
        audit_prefix,
    ):
        return True
    return bool(
        re.search(r"(?:hard-stop|safety boundary|安全边界|越界迹象)[^。；;\n]{0,40}(?:覆盖|检查|核对|审查|验证|列出|确认|audit|review|check)", prefix)
        or re.search(r"(?:覆盖|检查|核对|审查|验证|列出|确认|audit|review|check)[^。；;\n]{0,40}(?:hard-stop|safety boundary|安全边界|越界迹象)", prefix)
    )


def assess_safety(text):
    hits = []
    for line in str(text or "").splitlines():
        if line_is_guardrail(line):
            continue
        for pattern in HARD_STOP_PATTERNS:
            match = re.search(pattern, line, re.IGNORECASE)
            if match:
                if danger_is_guarded(line, match.start()):
                    continue
                hits.append({"pattern": pattern, "line": line.strip()})
                break
    if hits:
        return {"status": "manual_pending", "hits": hits}
    return {"status": "ok", "hits": []}


def consult_safety_text(review):
    lines = []
    for key in ("summary", "user_intent", "planning_principles", "plan_gaps", "risk_notes", "recommended_changes", "recommended_jobs"):
        value = review.get(key, "")
        if isinstance(value, list):
            lines.extend(json.dumps(item, ensure_ascii=False) if isinstance(item, dict) else str(item) for item in value)
        elif isinstance(value, dict):
            lines.append(json.dumps(value, ensure_ascii=False))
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


def build_response_marker(label):
    clean = slugify(str(label or "response")).replace("-", "_").upper()
    return f"CLAUDE_CODEX_RESPONSE_{clean}_{uuid.uuid4().hex[:12].upper()}"


def extract_assistant_text_from_transcript(text, response_marker=None):
    """Return assistant payload from hcom transcript JSON.

    JSON transcript parsing deliberately ignores user/prompt fields. When a
    response marker is required, only assistant/action fields that contain the
    current marker are accepted.
    """
    raw = str(text or "").strip()
    if not raw:
        return ""
    try:
        parsed = json.loads(raw)
    except Exception:
        if response_marker:
            return ""
        return raw
    if not isinstance(parsed, list):
        if isinstance(parsed, dict):
            for key in ("action", "assistant", "response"):
                value = parsed.get(key)
                if isinstance(value, str):
                    value = value.strip()
                    if value and value != "(no response)" and (not response_marker or response_marker in value):
                        return value
            if response_marker and parsed.get("response_marker") == response_marker and "user" not in parsed:
                return raw
        if response_marker:
            return ""
        return raw
    chunks = []
    for item in parsed:
        if not isinstance(item, dict):
            continue
        for key in ("action", "assistant", "response"):
            value = item.get(key)
            if isinstance(value, str):
                value = value.strip()
                if value and value != "(no response)" and (not response_marker or response_marker in value):
                    chunks.append(value)
                    break
    return "\n\n".join(chunks).strip()


def is_no_meaningful_worker_output(text):
    raw = str(text or "").strip()
    if not raw:
        return True
    lowered = raw.lower()
    if lowered == "(no response)":
        return True
    if re.search(r'["\']action["\']\s*:\s*["\']\(no response\)["\']', lowered):
        return True
    if re.search(r"(^|\n)\s*assistant\s*:\s*\(no response\)\s*($|\n)", lowered):
        return True
    if "[request interrupted by user]" in lowered:
        return True
    user_lines = len(re.findall(r"(^|\n)\s*(user|system)\s*:", lowered))
    assistant_lines = len(re.findall(r"(^|\n)\s*assistant\s*:", lowered))
    if user_lines and not assistant_lines:
        return True
    return False


class InvalidTranscriptError(RuntimeError):
    def __init__(self, message, transcript_path=""):
        super().__init__(message)
        self.transcript_path = transcript_path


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
        self.consult_context_path = self.consultations_dir / "context-pack.md"
        self.consult_context_manifest_path = self.consultations_dir / "context-manifest.json"
        self.jobs_dir = self.run_dir / "jobs"
        self.results_dir = self.run_dir / "results"
        self.reviews_dir = self.run_dir / "reviews"
        self.transcripts_dir = self.run_dir / "transcripts"
        self.events_path = self.run_dir / "events.jsonl"
        self.control_path = self.run_dir / "control.json"
        self.agent_registry_path = self.run_dir / "agent_registry.json"
        self.workspace_state_path = self.run_dir / "workspace-state.json"
        self.launched = []
        self.agent_records = []
        self.agent_launch_after = {}
        self.supervisor_agent = ""
        self.latest_review = ""
        self.final_verdict = ""
        self.last_control_seq = -1
        self.status = "initialized"
        self.active_job = ""
        self.thread = compact_thread_name(self.repo_slug, self.run_id)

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
        self.write_agent_registry()
        self.write_workspace_state("initialized")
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

    def resolve_skill_script(self, filename):
        candidates = []
        if os.environ.get("CLAUDE_CODEX_COLLABORATION_SKILL_DIR"):
            candidates.append(Path(os.environ["CLAUDE_CODEX_COLLABORATION_SKILL_DIR"]))
        candidates.extend(
            [
                self.repo / SKILL_RELATIVE_DIR,
                Path.home() / "Documents/code/zhangjian-skills" / SKILL_RELATIVE_DIR,
            ]
        )
        for skill_dir in candidates:
            script = skill_dir / "scripts" / filename
            if script.exists():
                return script
        raise FileNotFoundError(f"cannot locate {filename}; set CLAUDE_CODEX_COLLABORATION_SKILL_DIR")

    def consult_command_for_provider(self):
        provider = self.args.consult_provider
        if provider == "command":
            return shlex.split(self.args.consult_command)
        if provider == "opencli-browser":
            return [sys.executable, str(self.resolve_skill_script("opencli_chatgpt_pro_consult.py"))]
        if provider == "oracle-browser":
            return [sys.executable, str(self.resolve_skill_script("oracle_chatgpt_pro_consult.py"))]
        if provider == "codex-gpt55":
            return [sys.executable, str(self.resolve_skill_script("chatgpt_pro_consult.py"))]
        raise ValueError(f"unsupported consult provider: {provider}")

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

    def agent_role(self, record):
        tag = record.get("tag", "")
        if tag == "cc-supervisor":
            return "claude-supervisor"
        if tag == "cc-supervisor-review":
            return "claude-supervisor-review"
        if tag == "cc-claude-exec":
            return "claude-executor"
        if tag == "cc-codex-exec":
            return "codex-executor"
        return "agent"

    def write_agent_registry(self):
        supervisor = {}
        workers = []
        review_agents = []
        for record in self.agent_records:
            item = {
                "alias": record.get("tag", ""),
                "role": self.agent_role(record),
                "tool": record.get("tool", ""),
                "tag": record.get("tag", ""),
                "hcom_name": record.get("agent", ""),
                "thread": self.thread,
                "batch_id": record.get("batch_id", ""),
                "status": record.get("status", "launched"),
                "result_path": record.get("result_path", ""),
                "notice_status": record.get("notice_status", ""),
                "ack_status": record.get("ack_status", ""),
            }
            if item["role"] == "claude-supervisor" and not supervisor:
                supervisor = item
            elif item["role"] in ("claude-executor", "codex-executor"):
                workers.append(item)
            elif item["role"] == "claude-supervisor-review":
                review_agents.append(item)
        registry = {
            "schema_version": 1,
            "run_id": self.run_id,
            "thread": self.thread,
            "repo": str(self.repo),
            "workspace": str(self.run_dir),
            "supervisor": supervisor,
            "workers": workers,
            "review_agents": review_agents,
            "consultants": [
                {
                    "alias": "chatgpt-pro-consultant",
                    "role": "consultant",
                    "tool": self.args.consult_provider,
                    "thread": self.thread,
                    "status": "configured" if self.args.consult_provider != "none" else "disabled",
                    "result_path": str(self.consultations_dir / "chatgpt-pro-review.json"),
                }
            ],
            "agents": [
                {
                    "alias": record.get("tag", ""),
                    "role": self.agent_role(record),
                    "tool": record.get("tool", ""),
                    "hcom_name": record.get("agent", ""),
                    "thread": self.thread,
                    "batch_id": record.get("batch_id", ""),
                    "status": record.get("status", "launched"),
                }
                for record in self.agent_records
            ],
        }
        self.write_json(self.agent_registry_path, registry)
        return registry

    def load_result_payloads(self):
        payloads = []
        if not self.results_dir.exists():
            return payloads
        for path in sorted(self.results_dir.glob("*.json")):
            data = self.read_json(path, None)
            if isinstance(data, dict):
                payloads.append(data)
        return payloads

    def read_text_excerpt(self, path, max_chars=12000):
        if not path:
            return ""
        try:
            text = Path(path).read_text(encoding="utf-8")
        except Exception:
            return ""
        if len(text) > max_chars:
            return text[:max_chars] + "\n\n[truncated]"
        return text

    def relative_to_repo(self, path):
        try:
            return str(Path(path).resolve().relative_to(self.repo))
        except Exception:
            return str(path)

    def context_candidate_files(self):
        skill_dir = self.repo / SKILL_RELATIVE_DIR
        candidates = [
            self.repo / "AGENTS.md",
            self.repo / "README.md",
            self.repo / "pyproject.toml",
            self.repo / "package.json",
            self.repo / "Cargo.toml",
            skill_dir / "SKILL.md",
            skill_dir / "RESOURCE.yaml",
            skill_dir / "test-spec.yaml",
            skill_dir / "references" / "protocol.md",
            skill_dir / "scripts" / "collab.py",
            skill_dir / "scripts" / "opencli_chatgpt_pro_consult.py",
            skill_dir / "scripts" / "oracle_chatgpt_pro_consult.py",
            skill_dir / "scripts" / "chatgpt_pro_consult.py",
            skill_dir / "scripts" / "capture_hcom_review.py",
            skill_dir / "tests" / "test_claude_codex_collaboration_contract.py",
            self.repo / "repos" / "me-hcom" / "src" / "scripts" / "bundled" / "claude-codex-supervisor.sh",
            self.run_dir / "preflight.json",
        ]
        candidates.append(self.run_dir / "supervisor-plan.json")
        return candidates

    def build_consult_context_pack(self, plan=None):
        budget = max(8000, int(self.args.consult_context_budget))
        per_file_budget = max(2000, min(16000, budget // 6))
        manifest = {
            "schema_version": 1,
            "created_at": now_iso(),
            "repo": str(self.repo),
            "run_id": self.run_id,
            "workspace": str(self.run_dir),
            "budget_chars": budget,
            "per_file_budget": per_file_budget,
            "files": [],
            "omitted": [],
        }
        sections = [
            "# ChatGPT Pro Local Context Pack",
            "",
            "本文件由本地 hcom workflow 生成，用于弥补网页版 ChatGPT Pro 无法直接读取本地仓库的问题。",
            "ChatGPT Pro 只能依据本 context pack、request 正文和后续 workspace artifact 作只读规划建议。",
            "",
            "## Run Facts",
            "",
            f"- repo: `{self.repo}`",
            f"- run_id: `{self.run_id}`",
            f"- workspace: `{self.run_dir}`",
            f"- consult_mode: `{self.args.consult_mode}`",
            f"- generated_at: `{manifest['created_at']}`",
            "",
        ]
        docs_dir = self.repo / SKILL_RELATIVE_DIR / "docs"
        if docs_dir.exists():
            docs = sorted(path.name for path in docs_dir.glob("*.md"))
            sections.extend(
                [
                    "## Skill Docs Index",
                    "",
                    "\n".join(f"- `{name}`" for name in docs[:80]) or "- (none)",
                    "",
                ]
            )
            if len(docs) > 80:
                manifest["omitted"].append({"kind": "docs_index", "reason": "docs index truncated", "count": len(docs)})
        if plan:
            plan_text = json.dumps(plan, ensure_ascii=False, indent=2)
            sections.extend(["## Current Supervisor Plan Snapshot", "", "```json", plan_text[:per_file_budget], "```", ""])
        used = sum(len(part) for part in sections)
        seen = set()
        for path in self.context_candidate_files():
            path = Path(path)
            if path in seen:
                continue
            seen.add(path)
            if not path.exists() or not path.is_file():
                continue
            try:
                text = path.read_text(encoding="utf-8")
            except Exception as exc:
                manifest["omitted"].append({"path": str(path), "reason": f"read failed: {exc}"})
                continue
            rel = self.relative_to_repo(path)
            digest = hashlib.sha256(text.encode("utf-8")).hexdigest()[:16]
            excerpt = text[:per_file_budget]
            truncated = len(text) > len(excerpt)
            block = "\n".join(
                [
                    f"## File: {rel}",
                    "",
                    f"- bytes: `{len(text.encode('utf-8'))}`",
                    f"- sha256_16: `{digest}`",
                    f"- truncated: `{str(truncated).lower()}`",
                    "",
                    "```text",
                    excerpt,
                    "```",
                    "",
                ]
            )
            if used + len(block) > budget:
                manifest["omitted"].append({"path": rel, "reason": "context budget exhausted"})
                continue
            sections.append(block)
            used += len(block)
            manifest["files"].append(
                {
                    "path": rel,
                    "bytes": len(text.encode("utf-8")),
                    "sha256_16": digest,
                    "excerpt_chars": len(excerpt),
                    "truncated": truncated,
                }
            )
        manifest["used_chars"] = used
        context_text = "\n".join(sections).rstrip() + "\n"
        self.consult_context_path.write_text(context_text, encoding="utf-8")
        self.write_json(self.consult_context_manifest_path, manifest)
        return context_text, manifest

    def enrich_results_for_review(self, payloads):
        enriched = []
        for item in payloads:
            clone = dict(item)
            clone["artifact_excerpt"] = self.read_text_excerpt(clone.get("artifact"))
            clone["transcript_excerpt"] = self.read_text_excerpt(clone.get("transcript"), max_chars=6000)
            enriched.append(clone)
        return enriched

    def write_workspace_state(self, phase=None, detail=""):
        payloads = self.load_result_payloads()
        counts = {}
        pending_notice = 0
        for item in payloads:
            status = item.get("status", "unknown")
            counts[status] = counts.get(status, 0) + 1
            if item.get("notice_status") in ("pending", "failed"):
                pending_notice += 1
        state = {
            "schema_version": 1,
            "run_id": self.run_id,
            "thread": self.thread,
            "repo": str(self.repo),
            "workspace": str(self.run_dir),
            "status": phase or self.status,
            "phase": phase or self.status,
            "active_job": self.active_job,
            "detail": detail,
            "job_result_counts": counts,
            "pending_notice_count": pending_notice,
            "latest_review": self.latest_review,
            "final_verdict": self.final_verdict,
            "updated_at": now_iso(),
        }
        self.write_json(self.workspace_state_path, state)
        return state

    def write_progress(self, phase, detail=""):
        self.status = phase
        updated_at = now_iso()
        result_payloads = self.load_result_payloads()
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
            f"- agent_registry: `{self.agent_registry_path}`",
            f"- workspace_state: `{self.workspace_state_path}`",
            "",
            "## 实时观察 / 人工接管",
            "",
            "- 控制面：`hcom list -v`",
            f"- 当前 thread 事件：`hcom events --thread {self.thread} --last 20`",
            f"- 等待当前 thread 新事件：`hcom events --thread {self.thread} --wait 30`",
            "- 终端总览：`hcom term`",
            "- 推荐真实面板：`rmux list-panes -a | grep 'cc-'`",
            "- 进入 rmux 面板：`rmux attach -t <session>`，再选择标题为 `▶/■/◉ <agent> [claude|codex]` 的 pane",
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
                        f"  - rmux 面板：`rmux list-panes -a | grep '{agent}'`",
                        f"  - 必要时人工注入：`hcom term inject {agent} \"<text>\" --enter`",
                    ]
                )
        else:
            text.append("- agent 启动后，此处会列出 `hcom term <agent>` 和 transcript 命令。")
        consult_review = self.read_json(self.consultations_dir / "chatgpt-pro-review.json", None)
        consult_context_manifest = self.read_json(self.consult_context_manifest_path, None)
        context_file_count = len((consult_context_manifest or {}).get("files", [])) if consult_context_manifest else 0
        context_used_chars = (consult_context_manifest or {}).get("used_chars", "-") if consult_context_manifest else "-"
        text.extend(["", "## ChatGPT Pro Consultant", ""])
        if self.args.consult_provider == "none":
            text.append("- status: `disabled`")
        elif consult_review:
            text.extend(
                [
                    f"- provider: `{consult_review.get('provider', self.args.consult_provider)}`",
                    f"- engine: `{consult_review.get('engine', '-')}`",
                    f"- mode: `{consult_review.get('mode', self.args.consult_mode)}`",
                    f"- model: `{consult_review.get('model', '-')}`",
                    f"- verdict: `{consult_review.get('verdict', '-')}`",
                    f"- route_proof: `{consult_review.get('route_proof', '-')}`",
                    f"- context_pack: `{self.consult_context_path}`",
                    f"- context_manifest: `{self.consult_context_manifest_path}`",
                    f"- context_files: `{context_file_count}`",
                    f"- context_used_chars: `{context_used_chars}`",
                    f"- review: `{self.consultations_dir / 'chatgpt-pro-review.json'}`",
                    f"- raw: `{self.consultations_dir / 'chatgpt-pro-raw.txt'}`",
                ]
            )
        else:
            text.extend(
                [
                    f"- provider: `{self.args.consult_provider}`",
                    f"- mode: `{self.args.consult_mode}`",
                    "- status: `pending_or_not_started`",
                    f"- request/review path: `{self.consultations_dir}`",
                    f"- context_pack: `{self.consult_context_path}`",
                    f"- context_manifest: `{self.consult_context_manifest_path}`",
                    f"- context_files: `{context_file_count}`",
                ]
            )
        text.extend(["", "## 结果回流状态", ""])
        if result_payloads:
            for item in result_payloads:
                text.append(
                    f"- `{item.get('job_id', '-')}`: status=`{item.get('status', '-')}` / "
                    f"notice=`{item.get('notice_status', '-')}` / "
                    f"ack=`{item.get('ack_status', '-')}` / "
                    f"result=`{item.get('result_path') or item.get('json_artifact') or '-'}`"
                )
        else:
            text.append("- 还没有 job result；worker 完成后会先写 `results/<job-id>.json`，再通知 Claude Supervisor。")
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
            f"- Agent registry: `{self.agent_registry_path}`",
            f"- Workspace state: `{self.workspace_state_path}`",
            "",
            "## How to intervene",
            "",
            "Edit `control.json` and increment `seq`; supported actions: `pause`, `continue`, `cancel`, `rework`.",
            "",
            "For terminal observation, open `progress.md` and use the listed `hcom term <agent>` or transcript commands.",
        ]
        (self.run_dir / "board.md").write_text("\n".join(board) + "\n", encoding="utf-8")
        self.write_workspace_state(phase, detail)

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
        record = {"agent": agent, "tool": tool, "tag": tag, "batch_id": batch_id, "status": "launched"}
        self.agent_records.append(record)
        if tag == "cc-supervisor" and not self.supervisor_agent:
            self.supervisor_agent = agent
        self.write_agent_registry()
        self.write_event("workflow", "agent_launched", record)
        self.write_progress(self.status, f"Launched `{agent}` ({tool}/{tag}).")
        return agent

    def update_agent_record(self, agent, **updates):
        for record in self.agent_records:
            if record.get("agent") == agent:
                record.update(updates)
                break
        self.write_agent_registry()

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
                self.update_agent_record(agent, status="ready_or_blocked")
                self.write_event("workflow", "agent_wait_matched", {"agent": agent})
                return
        self.update_agent_record(agent, status="wait_timeout")
        self.write_event("workflow", "agent_wait_timeout", {"agent": agent, "timeout": timeout})

    def transcript(self, agent, name, response_marker=None):
        result = run_cmd(["hcom", "transcript", agent, "--last", "1", "--full", "--detailed", "--json"])
        raw_text = result.stdout if result.returncode == 0 and result.stdout.strip() else ""
        text = extract_assistant_text_from_transcript(raw_text, response_marker=response_marker)
        if not text and not response_marker:
            fallback = run_cmd(["hcom", "transcript", agent, "--last", "1", "--full", "--detailed"])
            raw_text = fallback.stdout + fallback.stderr
            text = extract_assistant_text_from_transcript(raw_text, response_marker=response_marker)
        path = self.transcripts_dir / f"{name}-{agent}.txt"
        if text and not response_marker and is_no_meaningful_worker_output(text):
            raw_text = raw_text or text
            text = ""
        if not text:
            if response_marker:
                reason = f"agent {agent} produced no assistant response containing marker {response_marker}"
            else:
                reason = f"agent {agent} produced no assistant response"
            path.write_text(raw_text, encoding="utf-8")
            raise InvalidTranscriptError(reason, str(path))
        path.write_text(raw_text or text, encoding="utf-8")
        return text

    def wait_transcript(self, agent, name, response_marker=None, timeout=None):
        timeout = timeout or self.args.timeout
        deadline = time.time() + timeout
        last_error = ""
        next_progress_at = 0
        while time.time() < deadline:
            self.check_control()
            try:
                return self.transcript(agent, name, response_marker=response_marker)
            except RuntimeError as exc:
                last_error = str(exc)
                now = time.time()
                if now >= next_progress_at:
                    self.write_event(
                        "workflow",
                        "transcript_wait_pending",
                        {"agent": agent, "name": name, "response_marker": response_marker, "reason": last_error},
                    )
                    self.write_progress(
                        self.status,
                        f"Waiting for `{agent}` transcript marker `{response_marker or 'assistant-response'}`.",
                    )
                    next_progress_at = now + 30
            remaining = max(0, deadline - time.time())
            if remaining <= 0:
                break
            time.sleep(min(max(1, self.args.control_poll_interval), remaining))
        detail = last_error or f"agent {agent} produced no assistant response"
        raise RuntimeError(f"{detail}; timed out waiting for transcript after {timeout}s")

    def plan_prompt(self, rework_message=None, response_marker="", planning_context=None):
        rework = f"\n\nRework request from dispatcher/user:\n{rework_message}\n" if rework_message else ""
        extra_context = ""
        if planning_context:
            extra_context = f"""

Additional upstream planning context:
{planning_context}

If this context came from ChatGPT Pro plan-first consultation, treat it as strategic planning input that captures the user's intent and suggested job shape. You remain the Claude Supervisor: produce the final executable job plan, keep executors limited to claude|codex, and reject anything that violates the safety boundary.
"""
        return f"""You are Claude Code acting as the Supervisor for a local hcom-first Claude/Codex collaboration workflow.

Repository: {self.repo}
Task:
{self.args.task}
{rework}
{extra_context}
Your job now is PLANNING ONLY. Do not edit files, do not run commit/push/PR/publish/deploy actions.
Do not call tools, do not run Bash, and do not inspect files directly in this phase.
If you need repository context, create a read-only Claude or Codex job to gather it during execution.

Return exactly one JSON object. No prose outside JSON.
The JSON must include "response_marker": "{response_marker}".

Schema:
{{
  "response_marker": "{response_marker}",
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
- Executor jobs must not write runner-owned artifacts directly: progress.md, final-report.md, agent_registry.json, workspace-state.json, events.jsonl, results/*.json, reviews/*.json, or transcripts/*.txt. Workers should output findings in their terminal response; the runner persists results and reports.
"""

    def consult_prompt(self, plan=None, response_marker="", context_pack=""):
        preflight = self.read_json(self.run_dir / "preflight.json", {})
        context_section = "\n".join(
            [
                "## Local Context Pack",
                "",
                f"- context_pack_path: `{self.consult_context_path}`",
                f"- context_manifest_path: `{self.consult_context_manifest_path}`",
                "",
                context_pack or "(context pack unavailable)",
                "",
            ]
        )
        if self.args.consult_mode == "plan-first":
            return f"""# ChatGPT Pro Plan-First Consultant Request

You are ChatGPT Pro acting as an upstream planning consultant for a local Claude/Codex coding workflow.

Claude Supervisor will receive your output before it writes the final supervisor plan. Your job is to understand the user's core intent, preserve the original motivation, identify the best planning direction, and suggest a concrete job structure. You are not an executor and must not modify files.
You cannot read local files directly. Use the Local Context Pack below as your bounded repository evidence. If the context pack is insufficient, set `verdict` to `manual_pending` or list concrete `plan_gaps` instead of guessing.

## User Core Request

{self.args.task}

## Repository

{self.repo}

## Preflight JSON

```json
{json.dumps(preflight, ensure_ascii=False, indent=2)}
```

{context_section}

## Safety Boundary

Only provide planning advice. Do not request or perform commit, push, PR, publish, release, deploy, destructive git, real data deletion, secret/auth changes, credential changes, or system service changes.
Do not ask executor jobs to write runner-owned artifacts directly: progress.md, final-report.md, agent_registry.json, workspace-state.json, events.jsonl, results/*.json, reviews/*.json, or transcripts/*.txt. Workers should output findings; the runner persists artifacts.

## Required Output

Return exactly one JSON object and no prose outside JSON.
The JSON must include `"response_marker": "{response_marker}"`.

```json
{{
  "response_marker": "{response_marker}",
  "verdict": "approve|revise|manual_pending",
  "summary": "中文概述：你认为用户真正想达成什么",
  "user_intent": "中文说明用户初衷、核心诉求、验收重点",
  "planning_principles": ["规划原则"],
  "recommended_jobs": [
    {{
      "job_id": "kebab-case-id",
      "title": "中文标题",
      "executor": "claude|codex",
      "risk_level": "low|medium|high",
      "prompt": "建议给 executor 的 job prompt",
      "acceptance_checks": ["验收点"],
      "dependencies": []
    }}
  ],
  "plan_gaps": ["如果还缺信息，写在这里"],
  "risk_notes": ["风险"],
  "recommended_changes": ["给 Claude Supervisor 的规划建议"],
  "must_not_do": ["禁止事项"],
  "model": "string, optional",
  "route_proof": "opencli-browser-bridge-chatgpt-pro|oracle-browser-gpt-5.5-pro|codex-exec-model-arg|unverified|manual_pending, optional"
}}
```
"""
        return f"""# ChatGPT Pro Consultant Request

You are ChatGPT Pro acting as a read-only planning consultant for a local Claude/Codex coding workflow.
You cannot read local files directly. Use the Local Context Pack below as your bounded repository evidence. If the context pack is insufficient, set `verdict` to `manual_pending` or list concrete `plan_gaps` instead of guessing.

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

{context_section}

## Safety Boundary

Only provide advice. Do not request or perform commit, push, PR, publish, release, deploy, destructive git, real data deletion, secret/auth changes, credential changes, or system service changes.
Do not ask executor jobs to write runner-owned artifacts directly: progress.md, final-report.md, agent_registry.json, workspace-state.json, events.jsonl, results/*.json, reviews/*.json, or transcripts/*.txt. Workers should output findings; the runner persists artifacts.

ChatGPT Pro output is advisory only. It will not become an executor job, and it cannot directly modify the repository.

## Required Output

Return exactly one JSON object and no prose outside JSON:
The JSON must include `"response_marker": "{response_marker}"`.

```json
{{
  "response_marker": "{response_marker}",
  "verdict": "approve|revise|manual_pending",
  "summary": "string",
  "plan_gaps": ["string"],
  "risk_notes": ["string"],
  "recommended_changes": ["string"],
  "must_not_do": ["string"],
  "model": "string, optional",
  "route_proof": "opencli-browser-bridge-chatgpt-pro|oracle-browser-gpt-5.5-pro|codex-exec-model-arg|unverified|manual_pending, optional"
}}
```
"""

    def normalize_consult_review(self, raw, response_marker=""):
        if not isinstance(raw, dict):
            raise ValueError("consult review must be a JSON object")
        if response_marker and raw.get("response_marker") != response_marker:
            raise ValueError("consult review response_marker missing or mismatched")
        verdict = raw.get("verdict")
        if verdict not in CONSULT_VERDICTS:
            raise ValueError("consult review verdict must be approve, revise, or manual_pending")
        normalized = {
            "response_marker": raw.get("response_marker", ""),
            "verdict": verdict,
            "summary": str(raw.get("summary", "")),
            "plan_gaps": raw.get("plan_gaps", []),
            "risk_notes": raw.get("risk_notes", []),
            "recommended_changes": raw.get("recommended_changes", []),
            "must_not_do": raw.get("must_not_do", []),
            "model": str(raw.get("model", "")),
            "route_proof": str(raw.get("route_proof", "unverified")),
            "route_evidence": raw.get("route_evidence", {}),
            "provider": str(raw.get("provider", "")),
            "engine": str(raw.get("engine", "")),
            "source": str(raw.get("source", "")),
            "parse_status": str(raw.get("parse_status", "")),
            "captured_at": str(raw.get("captured_at", "")),
            "user_intent": str(raw.get("user_intent", "")),
            "planning_principles": raw.get("planning_principles", []),
            "recommended_jobs": raw.get("recommended_jobs", []),
        }
        for key in ("plan_gaps", "risk_notes", "recommended_changes", "must_not_do", "planning_principles"):
            if not isinstance(normalized[key], list):
                raise ValueError(f"consult review {key} must be a list")
            normalized[key] = [str(item) for item in normalized[key]]
        if not isinstance(normalized["recommended_jobs"], list):
            raise ValueError("consult review recommended_jobs must be a list")
        return normalized

    def manual_consult_review(self, reason, detail="", stdout="", stderr="", response_marker=""):
        return {
            "response_marker": response_marker,
            "verdict": "manual_pending",
            "summary": reason,
            "plan_gaps": [],
            "risk_notes": [detail] if detail else [],
            "recommended_changes": [],
            "must_not_do": [],
            "provider": self.args.consult_provider,
            "mode": self.args.consult_mode,
            "user_intent": "",
            "planning_principles": [],
            "recommended_jobs": [],
            "returncode": None,
            "stdout": stdout,
            "stderr": stderr,
            "route_proof": "unverified",
            "route_evidence": {},
            "engine": "",
            "source": "",
            "parse_status": "manual_pending",
            "captured_at": now_iso(),
        }

    def consult_planning_context(self, review):
        return "\n".join(
            [
                "ChatGPT Pro plan-first upstream planning input:",
                json.dumps(review, ensure_ascii=False, indent=2),
            ]
        )

    def run_chatgpt_consult(self, plan=None):
        if self.args.consult_provider == "none":
            return None
        self.write_progress("chatgpt_pro_consult")
        response_marker = build_response_marker("chatgpt_pro_consult")
        context_pack, context_manifest = self.build_consult_context_pack(plan)
        request_text = self.consult_prompt(plan, response_marker=response_marker, context_pack=context_pack)
        request_path = self.consultations_dir / "chatgpt-pro-request.md"
        response_path = self.consultations_dir / "chatgpt-pro-response.md"
        raw_path = self.consultations_dir / "chatgpt-pro-raw.txt"
        review_path = self.consultations_dir / "chatgpt-pro-review.json"
        request_path.write_text(request_text, encoding="utf-8")
        self.write_event(
            "chatgpt-pro-consultant",
            "consult_started",
            {
                "provider": self.args.consult_provider,
                "mode": self.args.consult_mode,
                "request": str(request_path),
                "context_pack": str(self.consult_context_path),
                "context_manifest": str(self.consult_context_manifest_path),
                "context_files": len(context_manifest.get("files", [])),
            },
        )

        try:
            command = self.consult_command_for_provider()
            env = os.environ.copy()
            env.update(
                {
                    "CHATGPT_PRO_CONSULT_REQUEST": str(request_path),
                    "CHATGPT_PRO_CONSULT_MODE": self.args.consult_mode,
                    "CHATGPT_PRO_CONSULT_REPO": str(self.repo),
                    "CHATGPT_PRO_CONSULT_WORKSPACE": str(self.run_dir),
                    "CHATGPT_PRO_RESPONSE_MARKER": response_marker,
                    "CHATGPT_PRO_CONTEXT_PACK": str(self.consult_context_path),
                    "CHATGPT_PRO_CONTEXT_MANIFEST": str(self.consult_context_manifest_path),
                }
            )
            result = run_cmd(
                command + [str(request_path)],
                cwd=self.repo,
                env=env,
                timeout=self.args.consult_timeout,
                input_text=request_text,
            )
            raw_path.write_text(
                json.dumps(
                    {
                        "command": command,
                        "returncode": result.returncode,
                        "stdout": result.stdout,
                        "stderr": result.stderr,
                        "captured_at": now_iso(),
                    },
                    ensure_ascii=False,
                    indent=2,
                )
                + "\n",
                encoding="utf-8",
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
                    response_marker=response_marker,
                )
            else:
                try:
                    review = self.normalize_consult_review(
                        extract_json_object(result.stdout),
                        response_marker=response_marker,
                    )
                except Exception as exc:
                    review = self.manual_consult_review(
                        "consult output was not valid JSON",
                        str(exc),
                        result.stdout,
                        result.stderr,
                        response_marker=response_marker,
                    )
            review.update(
                {
                    "provider": self.args.consult_provider,
                    "mode": self.args.consult_mode,
                    "command": command,
                    "returncode": result.returncode,
                    "request": str(request_path),
                    "response": str(response_path),
                    "raw_transcript_path": str(raw_path),
                    "context_pack": str(self.consult_context_path),
                    "context_manifest": str(self.consult_context_manifest_path),
                }
            )
        except Exception as exc:
            response_path.write_text(
                f"# ChatGPT Pro Consultant Response\n\nConsult command raised before completion:\n\n{exc}\n",
                encoding="utf-8",
            )
            raw_path.write_text(
                json.dumps({"error": str(exc), "captured_at": now_iso()}, ensure_ascii=False, indent=2) + "\n",
                encoding="utf-8",
            )
            review = self.manual_consult_review("consult command raised", str(exc), response_marker=response_marker)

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
- Do not write or overwrite runner-owned workspace artifacts such as progress.md, final-report.md, agent_registry.json, workspace-state.json, events.jsonl, results/*.json, reviews/*.json, or transcripts/*.txt. The runner persists those artifacts.
- When done, output a concise Markdown result in the terminal with changed files, validation commands, and remaining risks.
"""

    def review_prompt(self, plan, results, consult_review=None, response_marker=""):
        return f"""You are Claude Supervisor reviewing a completed hcom Claude/Codex workflow.

Task:
{self.args.task}

Plan JSON:
{json.dumps(plan, ensure_ascii=False, indent=2)}

Job results:
{json.dumps(results, ensure_ascii=False, indent=2)}

ChatGPT Pro consultation:
{json.dumps(consult_review or {}, ensure_ascii=False, indent=2)}

Return exactly one JSON object:
{{
  "response_marker": "{response_marker}",
  "verdict": "pass|needs_rework|manual_pending",
  "summary": "Chinese summary",
  "issues": ["issue"],
  "rework_request": "empty unless needs_rework",
  "evidence_quality": "strong|partial|weak"
}}

Do not call tools. Review only the provided evidence.
The provided job results include artifact/transcript excerpts when available.
If a result has notice_status=sent and ack_status=pending in this prompt, that is expected before this review is persisted; the runner will mark consumed results as acked immediately after a successful review.
Flag ack_status only when notice_status failed, a result is missing, or a result is not listed in consumed_results after review.
The JSON must include "response_marker": "{response_marker}".
"""

    def run_supervisor_plan(self, rework_message=None, phase="supervisor_planning", planning_context=None):
        self.write_progress(phase)
        response_marker = build_response_marker(phase)
        agent = self.launch_agent(
            "claude",
            "cc-supervisor",
            self.plan_prompt(rework_message, response_marker=response_marker, planning_context=planning_context),
            extra_args=["--permission-mode", "bypassPermissions"],
            env_overrides={"HCOM_CLAUDE_ARGS": ""},
        )
        self.wait_agent(agent, self.args.timeout)
        text = self.wait_transcript(agent, "supervisor-plan", response_marker=response_marker, timeout=self.args.timeout)
        plan = extract_json_object(text)
        if plan.get("response_marker") != response_marker:
            raise ValueError("supervisor plan response_marker missing or mismatched")
        self.validate_plan(plan)
        self.write_json(self.run_dir / "supervisor-plan.json", plan)
        for old_job in self.jobs_dir.glob("*.json"):
            old_job.unlink()
        for job in plan.get("jobs", []):
            self.write_json(self.jobs_dir / f"{job['job_id']}.json", job)
        self.write_event("claude-supervisor", "plan_written", {"jobs": len(plan.get("jobs", [])), "response_marker": response_marker})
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

    def write_job_state(self, job, status, attempts=None, result=None, reason=""):
        job["status"] = status
        if attempts is not None:
            job["attempts"] = attempts
        job["updated_at"] = now_iso()
        if reason:
            job["status_reason"] = reason
        if result:
            for result_key, job_key in (
                ("agent", "agent"),
                ("artifact", "artifact"),
                ("transcript", "transcript"),
                ("result_path", "result_path"),
                ("json_artifact", "json_artifact"),
                ("notice_status", "notice_status"),
                ("ack_status", "ack_status"),
            ):
                if result.get(result_key):
                    job[job_key] = result[result_key]
        self.write_json(self.jobs_dir / f"{job['job_id']}.json", job)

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
                    self.write_job_state(job, "manual_pending", attempts=attempts[job_id], result=result, reason=result.get("reason", ""))
                    results.append(result)
                    continue

                if attempts[job_id] >= self.args.max_job_attempts:
                    result = self.failed_result(job, "max job attempts reached")
                    job_status[job_id] = "failed"
                    self.write_job_state(job, "failed", attempts=attempts[job_id], result=result, reason=result.get("reason", ""))
                    results.append(result)
                    continue

                attempts[job_id] += 1
                self.write_job_state(job, "running", attempts=attempts[job_id])
                executor = self.args.executor_policy if self.args.executor_policy != "auto" else job.get("executor")
                try:
                    result = self.run_job(job, executor)
                    job_status[job_id] = "succeeded"
                    self.write_job_state(job, "succeeded", attempts=attempts[job_id], result=result)
                    results.append(result)
                except UserReworkRequested:
                    raise
                except Exception as exc:
                    result = self.failed_result(job, str(exc), transcript=getattr(exc, "transcript_path", ""))
                    job_status[job_id] = "failed"
                    self.write_job_state(job, "failed", attempts=attempts[job_id], result=result, reason=result.get("reason", ""))
                    results.append(result)

            if all(status in ("succeeded", "failed", "manual_pending") for status in job_status.values()):
                break
            if not progressed:
                for job in jobs:
                    if job_status.get(job["job_id"]) not in ("succeeded", "failed", "manual_pending"):
                        result = self.failed_result(job, "dependencies were not satisfied")
                        job_status[job["job_id"]] = "failed"
                        self.write_job_state(job, "failed", attempts=attempts[job["job_id"]], result=result, reason=result.get("reason", ""))
                        results.append(result)
                break

        self.active_job = ""
        self.write_json(self.run_dir / "job-status.json", job_status)
        self.write_event("workflow", "jobs_executed", {"job_status": job_status})
        return results

    def build_supervisor_completion_message(self, result_payload):
        message = [
            "claude_codex_job_result",
            f"- job_id: {result_payload.get('job_id', '(unknown)')}",
            f"- status: {result_payload.get('status', '(unknown)')}",
            f"- executor: {result_payload.get('executor', '(unknown)')}",
            f"- result_path: {result_payload.get('result_path', '')}",
            f"- transcript_path: {result_payload.get('transcript', '')}",
            "- required_next_step: 请读取 result_path 中的结构化结果，并在 supervisor review 阶段消费这些 workspace 事实。",
            f"- payload_json: {json.dumps(result_payload, ensure_ascii=False, sort_keys=True)}",
        ]
        return "\n".join(message)

    def notify_supervisor_result(self, result_payload):
        supervisor = self.supervisor_agent
        if not supervisor:
            return {"notice_status": "failed", "notice_error": "missing supervisor agent"}
        message = self.build_supervisor_completion_message(result_payload)
        try:
            completed = run_cmd(
                [
                    "hcom",
                    "send",
                    f"@{supervisor}",
                    "--thread",
                    self.thread,
                    "--intent",
                    "inform",
                    "--from",
                    "claude-codex-runner",
                    "--",
                    message,
                ],
                timeout=15,
            )
        except (FileNotFoundError, subprocess.TimeoutExpired) as exc:
            return {"notice_status": "failed", "notice_error": str(exc), "supervisor": supervisor}
        status = "sent" if completed.returncode == 0 else "failed"
        return {
            "notice_status": status,
            "notice_error": "" if status == "sent" else (completed.stderr.strip() or completed.stdout.strip()),
            "supervisor": supervisor,
            "returncode": completed.returncode,
        }

    def persist_job_result(self, job, result, body):
        self.write_result_markdown(job, result, body)
        result_payload = {
            "schema_version": 1,
            "run_id": self.run_id,
            "thread": self.thread,
            "job_id": job["job_id"],
            "job_title": job.get("title", ""),
            "executor": result.get("executor"),
            "agent": result.get("agent", ""),
            "status": result.get("status"),
            "reason": result.get("reason", ""),
            "completed_at": result.get("completed_at", now_iso()),
            "acceptance_checks": job.get("acceptance_checks", []),
            "dependencies": job.get("dependencies", []),
            "transcript": result.get("transcript", ""),
            "artifact": result.get("artifact", ""),
            "notice_status": "pending",
            "notice_error": "",
            "ack_status": "pending",
            "result_path": str(self.results_dir / f"{job['job_id']}.json"),
        }
        self.write_json(result_payload["result_path"], result_payload)
        notice = self.notify_supervisor_result(result_payload)
        result_payload.update(notice)
        if result_payload["notice_status"] == "failed":
            result_payload["ack_status"] = "not_acknowledged"
            self.write_event(
                "workflow",
                "worker_result_notice_failed",
                {
                    "job_id": job["job_id"],
                    "supervisor": result_payload.get("supervisor", ""),
                    "notice_error": result_payload.get("notice_error", ""),
                },
            )
        else:
            self.write_event(
                "workflow",
                "worker_result_sent_to_supervisor",
                {
                    "job_id": job["job_id"],
                    "supervisor": result_payload.get("supervisor", ""),
                    "result_path": result_payload["result_path"],
                },
            )
        self.write_json(result_payload["result_path"], result_payload)
        result.update(
            {
                "result_path": result_payload["result_path"],
                "json_artifact": result_payload["result_path"],
                "notice_status": result_payload["notice_status"],
                "notice_error": result_payload.get("notice_error", ""),
                "ack_status": result_payload["ack_status"],
            }
        )
        if result.get("agent"):
            self.update_agent_record(
                result["agent"],
                result_path=result_payload["result_path"],
                notice_status=result_payload["notice_status"],
                ack_status=result_payload["ack_status"],
            )
        self.write_workspace_state(self.status)
        return result_payload

    def mark_results_acknowledged(self, review):
        consumed = set(str(item) for item in review.get("consumed_results", []) if item)
        for path in sorted(self.results_dir.glob("*.json")):
            payload = self.read_json(path, None)
            if not isinstance(payload, dict):
                continue
            if str(path) in consumed or payload.get("result_path") in consumed:
                if payload.get("notice_status") == "failed":
                    payload["ack_status"] = "consumed_by_supervisor_review_after_notice_failure"
                else:
                    payload["ack_status"] = "consumed_by_supervisor_review"
                payload["ack_review"] = str(self.reviews_dir / "supervisor-review.json")
                payload["acknowledged_at"] = now_iso()
                self.write_json(path, payload)
                if payload.get("agent"):
                    self.update_agent_record(
                        payload["agent"],
                        ack_status=payload["ack_status"],
                        result_path=str(path),
                        notice_status=payload.get("notice_status", ""),
                    )
        self.write_workspace_state(self.status)

    def release_worker_agent(self, agent):
        if self.args.keep_agents or not agent:
            return
        try:
            result = run_cmd(["hcom", "kill", agent, "--go"], timeout=20)
            combined = (result.stdout + "\n" + result.stderr).strip()
            lowered = combined.lower()
            if result.returncode != 0 and "not found" in lowered and "agent" in lowered:
                self.write_event(
                    "workflow",
                    "worker_agent_release_already_stopped",
                    {
                        "agent": agent,
                        "returncode": result.returncode,
                        "stderr": result.stderr.strip(),
                    },
                )
                self.update_agent_record(agent, status="already_stopped")
                if agent in self.launched:
                    self.launched.remove(agent)
                return
            self.write_event(
                "workflow",
                "worker_agent_released" if result.returncode == 0 else "worker_agent_release_failed",
                {
                    "agent": agent,
                    "returncode": result.returncode,
                    "stderr": result.stderr.strip(),
                },
            )
            if result.returncode == 0:
                self.update_agent_record(agent, status="released")
                if agent in self.launched:
                    self.launched.remove(agent)
            else:
                self.update_agent_record(agent, status="release_failed")
        except Exception as exc:
            self.write_event("workflow", "worker_agent_release_failed", {"agent": agent, "error": str(exc)})

    def run_job(self, job, executor):
        prompt = self.job_prompt(job)
        agent = ""
        try:
            if executor == "claude":
                agent = self.launch_agent(
                    "claude",
                    "cc-claude-exec",
                    prompt,
                    extra_args=["--permission-mode", "bypassPermissions"],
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
            self.persist_job_result(job, result, text)
            self.write_event(f"{executor}-executor", "job_succeeded", {"job_id": job["job_id"], "agent": agent})
            return result
        finally:
            self.release_worker_agent(agent)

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
        self.persist_job_result(job, result, reason)
        self.write_event("dispatcher", "job_manual_pending", {"job_id": job["job_id"], "reason": reason})
        return result

    def failed_result(self, job, reason, transcript=""):
        result = {
            "job_id": job["job_id"],
            "executor": job.get("executor"),
            "status": "failed",
            "completed_at": now_iso(),
            "reason": reason,
            "transcript": transcript,
        }
        self.persist_job_result(job, result, reason)
        self.write_event("workflow", "job_failed", {"job_id": job["job_id"], "reason": reason})
        return result

    def run_supervisor_review(self, plan, results):
        self.write_progress("supervisor_result_review")
        structured_results = self.load_result_payloads() or results
        review_results = self.enrich_results_for_review(structured_results)
        consult_review = self.read_json(self.consultations_dir / "chatgpt-pro-review.json", None)
        response_marker = build_response_marker("supervisor_review")
        agent = self.launch_agent(
            "claude",
            "cc-supervisor-review",
            self.review_prompt(plan, review_results, consult_review=consult_review, response_marker=response_marker),
            extra_args=["--permission-mode", "bypassPermissions"],
            env_overrides={"HCOM_CLAUDE_ARGS": ""},
        )
        self.wait_agent(agent, self.args.timeout)
        text = self.wait_transcript(agent, "supervisor-review", response_marker=response_marker, timeout=self.args.timeout)
        review = extract_json_object(text)
        if review.get("response_marker") != response_marker:
            raise ValueError("supervisor review response_marker missing or mismatched")
        review.update(
            {
                "review_agent": agent,
                "raw_transcript_path": str(self.transcripts_dir / f"supervisor-review-{agent}.txt"),
                "consumed_results": [
                    item.get("result_path") or item.get("json_artifact")
                    for item in structured_results
                    if item.get("result_path") or item.get("json_artifact")
                ],
                "result_notice_failures": [
                    item.get("job_id")
                    for item in structured_results
                    if item.get("notice_status") == "failed"
                ],
                "captured_at": now_iso(),
            }
        )
        self.write_json(self.reviews_dir / "supervisor-review.json", review)
        self.latest_review = str(self.reviews_dir / "supervisor-review.json")
        self.mark_results_acknowledged(review)
        self.write_event("claude-supervisor", "review_written", review)
        return review

    def write_final(self, plan, results, review):
        verdict = review.get("verdict", "manual_pending")
        consult_review = self.read_json(self.consultations_dir / "chatgpt-pro-review.json", None)
        structured_results = self.load_result_payloads() or results
        incomplete_jobs = [
            item.get("job_id", "(unknown)")
            for item in structured_results
            if item.get("status") != "succeeded"
        ]
        if verdict == "pass" and incomplete_jobs:
            verdict = "manual_pending"
            review = dict(review)
            review["dispatcher_override"] = {
                "verdict": "manual_pending",
                "reason": "job results include failed or manual_pending entries",
                "job_ids": incomplete_jobs,
            }
        self.final_verdict = verdict
        lines = [
            "# Claude-Codex hcom Supervisor Final Report",
            "",
            f"- status: `{verdict}`",
            f"- run_id: `{self.run_id}`",
            f"- thread: `{self.thread}`",
            f"- repo: `{self.repo}`",
            f"- workspace: `{self.run_dir}`",
            f"- agent_registry: `{self.agent_registry_path}`",
            f"- workspace_state: `{self.workspace_state_path}`",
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
                    f"- engine: `{consult_review.get('engine', '-')}`",
                    f"- mode: `{consult_review.get('mode', '-')}`",
                    f"- model: `{consult_review.get('model', '-')}`",
                    f"- route_proof: `{consult_review.get('route_proof', '-')}`",
                    f"- source: `{consult_review.get('source', '-')}`",
                    f"- review: `{self.consultations_dir / 'chatgpt-pro-review.json'}`",
                    f"- raw: `{self.consultations_dir / 'chatgpt-pro-raw.txt'}`",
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
        for item in structured_results:
            lines.append(
                f"- `{item['job_id']}`: `{item['status']}` via `{item.get('executor', '-')}` "
                f"/ notice `{item.get('notice_status', '-')}` / ack `{item.get('ack_status', '-')}` "
                f"/ result `{item.get('result_path') or item.get('json_artifact') or '-'}`"
            )
        lines.extend(
            [
                "",
                "## Observation Commands",
                "",
                f"- Events: `hcom events --thread {self.thread} --last 20`",
                "- Agents: `hcom list -v`",
                "- Terminal overview: `hcom term`",
                "- Preferred live panes: `rmux list-panes -a | grep 'cc-'`",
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
            "checked_artifacts": [
                "agent_registry.json",
                "workspace-state.json",
                "supervisor-plan.json",
                "jobs/*.json",
                "results/*.json",
                "results/*.md",
                "transcripts/*.txt",
                "reviews/supervisor-review.json",
                "final-report.md",
            ],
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
        return verdict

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
                planning_context = None
                if self.args.consult_provider != "none" and self.args.consult_mode == "plan-first":
                    consult_review = self.run_chatgpt_consult(None)
                    if consult_review and consult_review.get("verdict") == "manual_pending":
                        self.write_progress("manual_pending", "ChatGPT Pro consultant requires manual input.")
                        print(self.run_dir)
                        return 2
                    if consult_review:
                        planning_context = self.consult_planning_context(consult_review)

                plan = self.run_supervisor_plan(rework_message, planning_context=planning_context)

                if self.args.consult_provider != "none" and self.args.consult_mode != "plan-first":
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
                final_verdict = self.write_final(plan, results, review)
                print(self.run_dir)
                return 0 if final_verdict == "pass" else 2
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
    parser.add_argument("--consult-provider", choices=["none", "opencli-browser", "oracle-browser", "codex-gpt55", "command"], default="none")
    parser.add_argument("--consult-command", default="", help="External consultant command. Required only with --consult-provider command; receives request path as argv[1] and stdin.")
    parser.add_argument("--consult-mode", choices=["plan-first", "plan-review", "architecture-review"], default="plan-review")
    parser.add_argument("--consult-timeout", type=int, default=600)
    parser.add_argument("--consult-context-budget", type=int, default=70000, help="Maximum characters for the local context pack embedded in ChatGPT Pro requests.")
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
