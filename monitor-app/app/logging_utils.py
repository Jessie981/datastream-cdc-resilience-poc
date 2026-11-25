"""結構化 log：輸出一行 JSON 到 stdout，Cloud Logging 會解析 severity / message 與其他欄位。

查詢範例（Cloud Logging）：
  jsonPayload.component="cdc-monitor" AND jsonPayload.scenario="G"
"""

from __future__ import annotations

import json
import sys
from datetime import datetime, timezone
from typing import Any


def log(message: str, severity: str = "INFO", **fields: Any) -> None:
    entry = {
        "severity": severity,
        "message": message,
        "component": "cdc-monitor",
        "time": datetime.now(timezone.utc).isoformat(),
        **fields,
    }
    print(json.dumps(entry, default=str, ensure_ascii=False), file=sys.stdout, flush=True)
