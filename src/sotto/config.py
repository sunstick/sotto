"""Runtime configuration and paths for Sotto."""
from __future__ import annotations

import json
import os
from dataclasses import asdict, dataclass, field
from pathlib import Path

PROJECT_ROOT = Path(__file__).resolve().parents[2]
SOTTO_HOME = Path(os.environ.get("SOTTO_HOME", Path.home() / ".sotto"))
SOCKET_PATH = SOTTO_HOME / "sottod.sock"
PID_PATH = SOTTO_HOME / "sottod.pid"
LOG_PATH = SOTTO_HOME / "sottod.log"
DB_PATH = SOTTO_HOME / "sotto.db"
CONFIG_PATH = SOTTO_HOME / "config.json"


@dataclass
class SottoConfig:
    # Stage 1 ASR (sglang_omni_mlx native C++ binary)
    asr_binary: str = str(PROJECT_ROOT / ".runtime" / "bin" / "qwen3_asr_server")
    asr_model_repo: str = "mlx-community/Qwen3-ASR-0.6B-4bit"
    asr_cache_limit_mb: int = 256
    asr_decode_interval_ms: int = 250
    asr_first_decode_ms: int = 300
    asr_max_segment_seconds: float = 25.0

    # Stage 2 LLM cleanup (local MLX worker with persistent system-prompt KV cache)
    llm_model_repo: str = "mlx-community/Qwen3-4B-Instruct-2507-4bit"
    llm_disable_thinking: bool = False
    llm_max_tokens: int = 384
    llm_cache_limit_mb: int = 512

    # Idle auto-unload policy (seconds; 0 disables auto-unload)
    llm_idle_unload_s: int = 600   # 10 min
    asr_idle_unload_s: int = 1200  # 20 min

    # Local loopback HTTP/WS bridge for native Sotto.app (0 disables TCP; Unix socket always enabled)
    http_host: str = "127.0.0.1"
    http_port: int = 18765

    # Defaults
    default_mode: str = "clean"    # raw | clean
    sample_rate: int = 16000
    channels: int = 1
    default_hotwords: list[str] = field(
        default_factory=lambda: [
            "sglang-omni",
            "Qwen3-ASR",
            "MLX",
            "sotto",
            "sottod",
            "Wispr Flow",
            "Apple Silicon",
            "OpenAI-compatible",
        ]
    )

    @classmethod
    def load(cls) -> "SottoConfig":
        SOTTO_HOME.mkdir(parents=True, exist_ok=True)
        env_asr = os.environ.get("SOTTO_ASR_BINARY")
        if CONFIG_PATH.exists():
            data = json.loads(CONFIG_PATH.read_text(encoding="utf-8"))
            valid = {k: v for k, v in data.items() if k in cls.__dataclass_fields__}
            cfg = cls(**valid)
            if env_asr and Path(env_asr).is_file():
                cfg.asr_binary = env_asr
        else:
            cfg = cls()
            if env_asr and Path(env_asr).is_file():
                cfg.asr_binary = env_asr
            cfg.save()
        return cfg

    def save(self) -> None:
        SOTTO_HOME.mkdir(parents=True, exist_ok=True)
        CONFIG_PATH.write_text(
            json.dumps(asdict(self), ensure_ascii=False, indent=2) + "\n",
            encoding="utf-8",
        )
