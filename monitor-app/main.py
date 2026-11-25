"""Cloud Run 入口：POST /check 由 Cloud Scheduler（OIDC）觸發。"""

from __future__ import annotations

import os

from flask import Flask, jsonify

from app.check import run_check
from app.config import load_config
from app.logging_utils import log

app = Flask(__name__)
CONFIG = load_config()


@app.get("/healthz")
def healthz():
    return "ok", 200


@app.post("/check")
def check():
    try:
        return jsonify(run_check(CONFIG)), 200
    except Exception as e:  # noqa: BLE001
        log("check crashed", severity="ERROR", error=f"{type(e).__name__}: {e}")
        # 回 500 讓 Scheduler 記錄失敗；檢查本身的異常（斷線等）一律回 200
        return jsonify({"error": str(e)}), 500


if __name__ == "__main__":
    # 本機測試：python main.py，然後 curl -X POST localhost:8080/check
    app.run(host="0.0.0.0", port=int(os.environ.get("PORT", "8080")))
