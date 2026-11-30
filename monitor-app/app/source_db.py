"""來源 SQL Server：連線檢查、CDC 狀態、heartbeat、筆數。

用 Cloud SQL Python Connector（走 IAM + TLS，不需要 authorized networks）。
注意：所以情境 A（Datastream IP 被拿掉）時，監控程式仍連得上 DB。
"""

from __future__ import annotations

from typing import Any

from google.cloud.sql.connector import Connector

from .config import Config


def _q(name: str) -> str:
    """SQL Server 識別字跳脫。"""
    return "[" + name.replace("]", "]]") + "]"


class SourceDB:
    def __init__(self, cfg: Config, password: str):
        self.cfg = cfg
        self.password = password
        self.connector = Connector()

    def close(self) -> None:
        self.connector.close()

    def _connect(self, database: str):
        return self.connector.connect(
            self.cfg.instance_connection_name,
            "pytds",
            user=self.cfg.db_user,
            password=self.password,
            db=database,
        )

    def observe(self) -> dict[str, Any]:
        """連 master 查 DB 是否存在 / CDC；再連來源 DB 查各表 CDC 狀態並寫 heartbeat。"""
        result: dict[str, Any] = {
            "instance_reachable": False,
            "db_exists": None,
            "db_cdc_enabled": None,
            # DB 建立到現在幾分鐘。用 DATEDIFF(create_date, GETDATE()) 在 SQL Server 端算，
            # 兩者都是伺服器當地時間 → 與時區無關（客戶地端可能不是 UTC）
            "db_age_minutes": None,
            "db_accessible": False,
            "tables": [],  # [{name, is_tracked_by_cdc, pk_column}]
            "capture_missing_columns": {},
            "heartbeat_written": False,
            "errors": [],
        }

        # 1. master：整台連得上嗎？DB 還在嗎？DB 層 CDC 還開著嗎？
        try:
            with self._connect("master") as conn, conn.cursor() as cur:
                cur.execute(
                    "SELECT is_cdc_enabled, state_desc, DATEDIFF(SECOND, create_date, GETDATE()) "
                    "FROM sys.databases WHERE name = %s",
                    (self.cfg.db_name,),
                )
                row = cur.fetchone()
            result["instance_reachable"] = True
            result["db_exists"] = row is not None
            if row is not None:
                result["db_cdc_enabled"] = bool(row[0])
                result["db_age_minutes"] = None if row[2] is None else row[2] / 60
        except Exception as e:  # noqa: BLE001 - 任何錯誤都視為整台連不上，記下原因
            result["errors"].append(f"master: {type(e).__name__}: {e}")
            return result

        if not result["db_exists"]:
            return result

        # 2. 來源 DB：各表 CDC 狀態、capture instance 欄位、寫 heartbeat
        schema = self.cfg.source_schema
        try:
            with self._connect(self.cfg.db_name) as conn, conn.cursor() as cur:
                result["db_accessible"] = True

                cur.execute(
                    """
                    SELECT t.name, t.is_tracked_by_cdc,
                           (SELECT MIN(c.name) FROM sys.index_columns ic
                              JOIN sys.indexes i ON i.object_id = ic.object_id AND i.index_id = ic.index_id
                              JOIN sys.columns c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
                             WHERE i.object_id = t.object_id AND i.is_primary_key = 1
                            HAVING COUNT(*) = 1) AS single_pk_column
                    FROM sys.tables t
                    WHERE SCHEMA_NAME(t.schema_id) = %s AND t.is_ms_shipped = 0
                    """,
                    (schema,),
                )
                result["tables"] = [
                    {"name": r[0], "is_tracked_by_cdc": bool(r[1]), "pk_column": r[2]}
                    for r in cur.fetchall()
                    if r[0] not in self.cfg.excluded_tables
                ]

                if result["db_cdc_enabled"]:
                    cur.execute(
                        """
                        SELECT OBJECT_NAME(ct.source_object_id), c.name
                        FROM cdc.change_tables ct
                        JOIN sys.columns c ON c.object_id = ct.source_object_id
                        WHERE NOT EXISTS (SELECT 1 FROM cdc.captured_columns cc
                                          WHERE cc.object_id = ct.object_id AND cc.column_name = c.name)
                        """
                    )
                    missing: dict[str, list[str]] = {}
                    for table, column in cur.fetchall():
                        missing.setdefault(table, []).append(column)
                    result["capture_missing_columns"] = missing

                try:
                    cur.execute(f"INSERT INTO {_q(schema)}.heartbeat (source) VALUES (%s)", ("cloud-run",))
                    conn.commit()
                    result["heartbeat_written"] = True
                except Exception as e:  # noqa: BLE001
                    result["errors"].append(f"heartbeat: {type(e).__name__}: {e}")
        except Exception as e:  # noqa: BLE001
            result["errors"].append(f"{self.cfg.db_name}: {type(e).__name__}: {e}")

        return result

    def count_upto(self, table: str, pk_column: str, max_pk: int) -> int:
        """來源中 pk <= max_pk 的筆數（跟 BigQuery 已到的範圍比，避開還在路上的新資料）。"""
        sql = f"SELECT COUNT_BIG(*) FROM {_q(self.cfg.source_schema)}.{_q(table)} WHERE {_q(pk_column)} <= %s"
        with self._connect(self.cfg.db_name) as conn, conn.cursor() as cur:
            cur.execute(sql, (max_pk,))
            return int(cur.fetchone()[0])

    def count_all(self, table: str) -> int:
        sql = f"SELECT COUNT_BIG(*) FROM {_q(self.cfg.source_schema)}.{_q(table)}"
        with self._connect(self.cfg.db_name) as conn, conn.cursor() as cur:
            cur.execute(sql)
            return int(cur.fetchone()[0])

