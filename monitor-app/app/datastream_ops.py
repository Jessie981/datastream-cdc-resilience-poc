"""Datastream API：讀 stream / object 狀態、resume、backfill。"""

from __future__ import annotations

from datetime import datetime, timezone
from typing import Any

from google.cloud import datastream_v1
from google.protobuf import field_mask_pb2

from .config import Config


class DatastreamOps:
    def __init__(self, cfg: Config):
        self.cfg = cfg
        self.client = datastream_v1.DatastreamClient()

    def observe(self) -> dict[str, Any]:
        stream = self.client.get_stream(name=self.cfg.stream_name)
        state = datastream_v1.Stream.State(stream.state).name

        minutes_since_update = None
        if stream.update_time:
            minutes_since_update = (datetime.now(timezone.utc) - stream.update_time).total_seconds() / 60

        objects = []
        for obj in self.client.list_stream_objects(parent=self.cfg.stream_name):
            objects.append({
                "name": obj.name,
                "display_name": obj.display_name,
                "errors": [f"{e.reason}: {e.message}" for e in obj.errors],
                "backfill_state": datastream_v1.BackfillJob.State(obj.backfill_job.state).name
                if obj.backfill_job else None,
            })

        return {
            "state": state,
            "errors": [{"reason": e.reason, "message": e.message, "time": e.error_time} for e in stream.errors],
            "minutes_since_update": minutes_since_update,
            "objects": objects,
        }

    def resume(self) -> str:
        """送出 resume，不等完成（Cloud Run 請求不宜久等）；回傳 operation name。"""
        op = self.client.update_stream(
            stream=datastream_v1.Stream(name=self.cfg.stream_name, state=datastream_v1.Stream.State.RUNNING),
            update_mask=field_mask_pb2.FieldMask(paths=["state"]),
        )
        return op.operation.name

    def backfill(self, object_name: str) -> str:
        resp = self.client.start_backfill_job(object_=object_name)
        return datastream_v1.BackfillJob.State(resp.object_.backfill_job.state).name
