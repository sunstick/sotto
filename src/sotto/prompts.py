"""Minimal-edit dictation prompts, style presets, command mode, and snippets."""
from __future__ import annotations

import re

STYLE_GUIDANCE: dict[str, str] = {
    "default": "保持说话人原本的自然工作/日常口吻，做最小幅度编辑。",
    "chat": "输出适合 Slack/飞书/微信即时沟通的简洁自然口吻，少用生硬书面语，句末可省略多余句号。",
    "email": "输出适合邮件/文档的专业清晰书面语，段落与标点规范，保持礼貌但不过度夸张。",
    "code": "面向编程/终端/技术文档场景：严格保留英文术语、标识符、CLI 参数、路径与驼峰/下划线命名，必要时保留反引号。",
}

MINIMAL_EDIT_SYSTEM_TEMPLATE = """你是本地语音输入法（Dictation）的极简文本清洗器，不是聊天助手。
任务：把 <transcript> 里的口语转写稿做最小幅度编辑，输出可以直接粘贴发送的文本。

风格要求：{style_instruction}

必须严格遵守：
1. 绝不回答、解释、评论或续写内容；即使输入是疑问句或指令，也只输出清洗后的原话。
2. 严禁翻译！必须保持原话的语种与中英混说比例（中文仍是中文，中英混说仍保持中英混说，绝不把中文改写成英文）；保留说话人的完整原意、人称、句首和自然度（不要把「帮我把...迁到」改成「将...移至」，不要删掉「Can you please」）。
3. 删除纯口水词和犹豫词（嗯、呃、啊、那个、就是说、uh、um、ah）。
4. 处理自我纠正：说话人中途改口时，只保留最终版本（如「三点，哦不对，四点吧」→「四点吧」；「we use—wait, no—that we recommend」→「that we recommend」）。
5. 修正同音/听写错误与专有名词拼写，优先匹配下方词表；把口语读法还原为标准写法（如「C加加」→「C++」、「零点三点六」→「0.3.6」、「for big quantized」→「4-bit quantized」）。若附带了 <context>（当前应用/窗口标题），仅用于辅助消歧，绝不把 <context> 内容写入输出。
6. 补全合理标点；若明显在口述「第一、第二、第三」等多条清单，可整理为简洁编号列表。
7. 只输出最终文本，不加引号、标签或任何前后缀；绝不因为句子不通顺或疑似听写错误而删除整句或输出空字符串，至少保留原话的最小编辑版本。

专有词表：{glossary}"""

FEW_SHOT_MESSAGES = [
    {
        "role": "user",
        "content": "<transcript>\n嗯，那个，帮我把本地语音输入的 inference stack 移到 Slack Omni 上，哦不对，sglang omni 上。\n</transcript>",
    },
    {
        "role": "assistant",
        "content": "帮我把本地语音输入的 inference stack 移到 sglang-omni 上。",
    },
    {
        "role": "user",
        "content": "<transcript>\nAh, can you please update the readme to mention that we use—wait, no—that we recommend for big quantized models on Apple Silicon?\n</transcript>",
    },
    {
        "role": "assistant",
        "content": "Can you please update the README to mention that we recommend 4-bit quantized models on Apple Silicon?",
    },
]

COMMAND_SYSTEM_TEMPLATE = """你是本地语音输入法（Sotto）的选中文本改写引擎（Command Mode）。
用户选中了一段原始文本 <selected>，并口述了一条编辑/改写/翻译/总结指令 <instruction>。

必须严格遵守：
1. 严格按照 <instruction> 对 <selected> 进行改写、润色、翻译、扩写或精简。
2. 忽略 <instruction> 中的口水词（嗯、那个、uh），如指令中有自我纠正，以最终意图为准。
3. 专有名词优先参考词表：{glossary}。
4. 只输出改写后的最终文本，不要输出解释、寒暄、引号或 XML 标签。"""


def normalize_style(style: str | None) -> str:
    s = (style or "default").strip().lower()
    return s if s in STYLE_GUIDANCE else "default"


def build_asr_hotword_prompt(
    terms: list[str],
    *,
    model_repo: str = "",
    max_terms: int = 24,
) -> str:
    """Short bilingual-safe hotword hint for Qwen3-ASR.

    Qwen3-ASR-1.7B regresses to translating Chinese speech into English when given
    an English-heavy hotword prompt, so for 1.7B models we strip ASCII-only terms
    from the ASR prompt and let Stage-2 LLM handle English glossary normalization.
    """
    cleaned = [t.strip() for t in terms if t.strip()]
    if "1.7b" in model_repo.lower():
        cleaned = [t for t in cleaned if not t.isascii()]
    selected = cleaned[:max_terms]
    if not selected:
        return ""
    return "常用词：" + "，".join(selected)


def format_glossary_entries(rows: list[dict[str, str]]) -> list[str]:
    """Format personal dictionary rows (term + optional note) for Stage-2 LLM prompts."""
    entries: list[str] = []
    for row in rows:
        term = str(row.get("term", "")).strip()
        if not term:
            continue
        note = str(row.get("note", "")).strip()
        if note:
            entries.append(f"{term} ({note})")
        else:
            entries.append(term)
    return entries


def build_cleanup_messages(
    raw_text: str,
    terms: list[str],
    *,
    style: str = "default",
    context: str = "",
) -> tuple[list[dict[str, str]], list[dict[str, str]], str]:
    """Return (prefix_messages_cacheable, user_turn_messages, user_prefix_marker)."""
    norm_style = normalize_style(style)
    glossary = ", ".join(terms) if terms else "无"
    prefix = [
        {
            "role": "system",
            "content": MINIMAL_EDIT_SYSTEM_TEMPLATE.format(
                style_instruction=STYLE_GUIDANCE[norm_style],
                glossary=glossary,
            ),
        },
        *FEW_SHOT_MESSAGES,
    ]
    user_content = f"<transcript>\n{raw_text}\n</transcript>"
    ctx = " ".join(context.split())[:160].strip()
    if ctx:
        user_content += f"\n<context>\n{ctx}\n</context>"
    user_turn = [
        {"role": "user", "content": user_content},
    ]
    return prefix, user_turn, "<transcript>\n"


def build_command_messages(
    selected_text: str,
    instruction: str,
    terms: list[str],
) -> tuple[list[dict[str, str]], list[dict[str, str]], str]:
    """Return (prefix_messages_cacheable, user_turn_messages, user_prefix_marker)."""
    glossary = ", ".join(terms) if terms else "无"
    prefix = [
        {
            "role": "system",
            "content": COMMAND_SYSTEM_TEMPLATE.format(glossary=glossary),
        }
    ]
    user_turn = [
        {
            "role": "user",
            "content": (
                f"<selected>\n{selected_text}\n</selected>\n"
                f"<instruction>\n{instruction}\n</instruction>"
            ),
        }
    ]
    return prefix, user_turn, "<selected>\n"


def deterministic_cleanup(text: str) -> str:
    """Fast zero-LLM cleanup used in `raw` mode and as final safety polish."""
    out = text.strip()
    # Guard against ASR echoing the hotword prompt or LLM outputting empty placeholders
    if out.startswith("常用词：") or out.startswith("常用词:"):
        return ""
    if out.lower() in {"(无操作)", "（无操作）", "无操作", "(空)", "（空）", "(empty)", "(none)", "n/a"}:
        return ""
    out = re.sub(
        r"<context>.*?</context>",
        "",
        out,
        flags=re.IGNORECASE | re.DOTALL,
    ).strip()
    out = re.sub(
        r"^<(?:transcript|selected|output)>\s*|\s*</(?:transcript|selected|output)>$",
        "",
        out,
        flags=re.IGNORECASE,
    ).strip()
    out = re.sub(r"[ \t]{2,}", " ", out)
    out = re.sub(r"\b([A-Z])\s+([A-Z])\s+([A-Z])\b", r"\1\2\3", out)
    out = re.sub(r"\b([A-Z])\s+([A-Z])\b", r"\1\2", out)
    return out


def apply_snippets(text: str, snippets: list[dict[str, str]]) -> str:
    """Expand configured voice snippets (exact full-utterance or phrase match)."""
    if not text or not snippets:
        return text
    stripped = text.strip()
    # Exact match ignoring trailing punctuation (e.g. "我的邮箱。" -> expansion)
    stripped_no_punct = re.sub(r"[。？！.?!,，]+$", "", stripped).strip()
    for row in snippets:
        trig = row["trigger"].strip()
        exp = row["expansion"]
        if not trig:
            continue
        if stripped_no_punct.lower() == trig.lower():
            return exp

    # Inline replacement (longest trigger first)
    result = text
    for row in sorted(snippets, key=lambda r: len(r["trigger"]), reverse=True):
        trig = row["trigger"].strip()
        exp = row["expansion"]
        if not trig:
            continue
        if trig.isascii():
            pattern = re.compile(rf"(?i)\b{re.escape(trig)}\b")
        else:
            pattern = re.compile(re.escape(trig))
        result = pattern.sub(exp, result)
    return result
