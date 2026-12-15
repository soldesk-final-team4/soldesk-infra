
#!/usr/bin/env python3

import copy
import json
import re
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]

DASHBOARD_DIR = (
    ROOT / "ansible/roles/monitoring/files/dashboards"
)

DASHBOARD_DIR.mkdir(parents=True, exist_ok=True)

DB_FILE = DASHBOARD_DIR / "database-ha.json"

DATASOURCE = {
    "type": "prometheus",
    "uid": "prometheus"
}

PREFIX = "aws_sol_dining_database_"

# 초기 허용 수집 지연: 15분
# 실제 CloudWatch/YACE 수집 주기에 따라 조정
FRESHNESS_LIMIT = 900

MANAGED = "[SOL-DB-SUMMARY]"


def metric(name):
    return PREFIX + name + "_maximum"


AGE = "time() - " + metric("collector_timestamp")

FRESH = (
    f"(({AGE}) >= 0 and ({AGE}) <= {FRESHNESS_LIMIT})"
)


def live(name):
    # 수집 정보가 오래되면 정상 상태로 표시하지 않음
    return f"({metric(name)}) and {FRESH}"


def value_mapping(values):
    return [{
        "type": "value",
        "options": {
            str(key): {
                "text": text,
                "color": color,
                "index": index
            }
            for index, (key, (text, color))
            in enumerate(values.items())
        }
    }]


def thresholds(steps=None):
    return {
        "mode": "absolute",
        "steps": [
            {"color": color, "value": value}
            for value, color in (
                steps or [(None, "gray")]
            )
        ]
    }


UNKNOWN = (-1, ("UNKNOWN", "gray"))

HEALTH = dict([
    UNKNOWN,
    (0, ("UNHEALTHY", "red")),
    (1, ("HEALTHY", "green"))
])

CONNECTED = dict([
    UNKNOWN,
    (0, ("DISCONNECTED", "red")),
    (1, ("CONNECTED", "green"))
])

WRITABLE = dict([
    UNKNOWN,
    (0, ("READ ONLY", "blue")),
    (1, ("WRITABLE", "green"))
])

CONTAINER = dict([
    UNKNOWN,
    (0, ("STOPPED", "red")),
    (1, ("RUNNING", "green"))
])

RDS_STATUS = dict([
    UNKNOWN,
    (0, ("OTHER STATE", "orange")),
    (1, ("AVAILABLE", "green")),
    (2, ("STOPPED", "red")),
    (3, ("STARTING", "orange")),
    (4, ("STOPPING", "orange"))
])

DIRECTION = dict([
    UNKNOWN,
    (0, ("TRANSITION / NONE", "orange")),
    (1, ("RDS → EC2", "green")),
    (2, ("EC2 → RDS", "blue"))
])

CHANNEL = dict([
    UNKNOWN,
    (0, ("NO CHANNEL", "red")),
    (1, ("ACTIVE", "green"))
])

ERROR = dict([
    UNKNOWN,
    (0, ("NO ERROR", "green"))
])

LAG = dict([UNKNOWN])


def stat(
    panel_id,
    title,
    expr,
    x,
    y,
    w=8,
    h=4,
    values=None,
    unit="none",
    steps=None,
    description=""
):
    return {
        "id": panel_id,
        "type": "stat",
        "title": title,
        "description": description,
        "datasource": DATASOURCE,
        "gridPos": {
            "x": x,
            "y": y,
            "w": w,
            "h": h
        },
        "targets": [{
            "refId": "A",
            "datasource": DATASOURCE,
            "editorMode": "code",
            "expr": expr,
            "instant": True,
            "range": False
        }],
        "fieldConfig": {
            "defaults": {
                "unit": unit,
                "decimals": 0,
                "noValue": "NO DATA",
                "color": {
                    "mode": "thresholds"
                },
                "mappings": value_mapping(values)
                if values else [],
                "thresholds": thresholds(steps)
            },
            "overrides": []
        },
        "options": {
            "colorMode": "value",
            "graphMode": "none",
            "justifyMode": "center",
            "orientation": "auto",
            "textMode": "value",
            "reduceOptions": {
                "calcs": ["lastNotNull"],
                "fields": "",
                "values": False
            }
        }
    }


def timeseries(
    panel_id,
    title,
    expr,
    x,
    y,
    w=24,
    h=8,
    unit="s"
):
    return {
        "id": panel_id,
        "type": "timeseries",
        "title": title,
        "datasource": DATASOURCE,
        "gridPos": {
            "x": x,
            "y": y,
            "w": w,
            "h": h
        },
        "targets": [{
            "refId": "A",
            "datasource": DATASOURCE,
            "editorMode": "code",
            "expr": expr,
            "instant": False,
            "range": True,
            "legendFormat": title
        }],
        "fieldConfig": {
            "defaults": {
                "unit": unit,
                "min": 0,
                "custom": {
                    "drawStyle": "line",
                    "lineWidth": 2,
                    "fillOpacity": 10,
                    "spanNulls": False
                }
            },
            "overrides": []
        },
        "options": {
            "legend": {
                "showLegend": True,
                "displayMode": "list",
                "placement": "bottom"
            },
            "tooltip": {
                "mode": "single"
            }
        }
    }


def row(panel_id, title, y, description=""):
    return {
        "id": panel_id,
        "type": "row",
        "title": title,
        "description": description,
        "collapsed": False,
        "gridPos": {
            "x": 0,
            "y": y,
            "w": 24,
            "h": 1
        },
        "panels": []
    }


LAG_STEPS = [
    (None, "gray"),
    (0, "green"),
    (5, "orange"),
    (30, "red")
]

ERROR_STEPS = [
    (None, "gray"),
    (0, "green"),
    (1, "red")
]

AGE_STEPS = [
    (None, "gray"),
    (0, "green"),
    (300, "orange"),
    (FRESHNESS_LIMIT, "red")
]

# 양쪽 DB의 writable 값이 모두 유효할 때만 계산
rds_write = live("rds_writable")
ec2_write = live("ec2_writable")

write_count = (
    f"(({rds_write}) >= 0) "
    f"+ (({ec2_write}) >= 0)"
)

WRITE_COUNT = {
    0: ("NO WRITER", "red"),
    1: ("SINGLE WRITER", "green"),
    2: ("POSSIBLE DUAL WRITE", "red")
}


def build_db_dashboard():
    panels = [
        row(1, "01. Database Status", 0),

        stat(
            2, "RDS Instance Status",
            live("rds_status_code"),
            0, 1, values=RDS_STATUS
        ),

        stat(
            3, "RDS SQL Connection",
            live("rds_sql_healthy"),
            8, 1, values=CONNECTED
        ),

        stat(
            4, "RDS Write Mode",
            live("rds_writable"),
            16, 1, values=WRITABLE
        ),

        stat(
            5, "EC2 MySQL Container",
            live("ec2_container_running"),
            0, 5, values=CONTAINER
        ),

        stat(
            6, "EC2 MySQL Connection",
            live("ec2_sql_healthy"),
            8, 5, values=CONNECTED
        ),

        stat(
            7, "EC2 Write Mode",
            live("ec2_writable"),
            16, 5, values=WRITABLE
        ),

        row(8, "02. CDC Replication", 9),

        stat(
            9, "Replication Direction",
            live("replication_direction"),
            0, 10, w=12, values=DIRECTION
        ),

        stat(
            10, "Replication Channel",
            live("replication_channel"),
            12, 10, w=12, values=CHANNEL
        ),

        stat(
            11, "Replica IO Thread",
            live("replication_io_healthy"),
            0, 14, values=HEALTH
        ),

        stat(
            12, "Replica SQL Thread",
            live("replication_sql_healthy"),
            8, 14, values=HEALTH
        ),

        stat(
            13, "Replication Lag",
            live("replication_lag_seconds"),
            16, 14, values=LAG,
            unit="s", steps=LAG_STEPS
        ),

        stat(
            14, "Replication IO Error",
            live("replication_io_error"),
            0, 18, w=12,
            values=ERROR,
            steps=ERROR_STEPS
        ),

        stat(
            15, "Replication SQL Error",
            live("replication_sql_error"),
            12, 18, w=12,
            values=ERROR,
            steps=ERROR_STEPS
        ),

        row(16, "03. Replication History", 22),

        timeseries(
            17, "Replication Lag History",
            f"({live('replication_lag_seconds')}) >= 0",
            0, 23
        ),

        row(18, "04. Monitoring Health", 31),

        stat(
            19, "Collector Freshness",
            AGE,
            0, 32, w=12,
            unit="s",
            steps=AGE_STEPS
        ),

        stat(
            20, "Database Write Safety",
            write_count,
            12, 32, w=12,
            values=WRITE_COUNT,
            description=(
                "Reported writable DB count. "
                "Maximum statistics can overlap "
                "during failover transitions."
            )
        ),

        row(21, "05. Database Alerts", 36),

        stat(
            22,
            "Critical DB Alerts",
            'count(ALERTS{alertstate="firing",scope="aws-db-ha",severity="critical"}) or vector(0)',
            0, 37,
            w=12,
            steps=[
                (None, "gray"),
                (0, "green"),
                (1, "red")
            ]
        ),

        stat(
            23,
            "Warning DB Alerts",
            'count(ALERTS{alertstate="firing",scope="aws-db-ha",severity="warning"}) or vector(0)',
            12, 37,
            w=12,
            steps=[
                (None, "gray"),
                (0, "green"),
                (1, "orange")
            ]
        )
    ]

    # 이미 DB dashboard 파일이 존재한다면 UID 유지
    uid = "sol-database-ha"

    if DB_FILE.exists():
        old = json.loads(
            DB_FILE.read_text(encoding="utf-8")
        )
        uid = old.get("uid") or uid

    return {
        "id": None,
        "uid": uid,
        "title": "SOL Dining - DB 통합 모니터링",
        "tags": [
            "SOL-Dining",
            "Database",
            "HA",
            "CDC"
        ],
        "timezone": "Asia/Seoul",
        "schemaVersion": 39,
        "version": 1,
        "editable": False,
        "refresh": "30s",
        "time": {
            "from": "now-1h",
            "to": "now"
        },
        "templating": {
            "list": []
        },
        "annotations": {
            "list": []
        },
        "panels": panels
    }


def normalize(title):
    return re.sub(
        r"[\W_]+", "",
        title.casefold()
    )


def find_overview():
    expected = normalize(
        "Sol Dining - 서비스 현황"
    )

    for path in sorted(DASHBOARD_DIR.glob("*.json")):
        if path == DB_FILE:
            continue

        dashboard = json.loads(
            path.read_text(encoding="utf-8")
        )

        if normalize(
            dashboard.get("title", "")
        ) == expected:
            return path, dashboard

    raise RuntimeError(
        "기존 서비스 현황 대시보드 JSON을 찾지 못했습니다."
    )


def walk_panels(panels):
    for panel in panels:
        yield panel
        yield from walk_panels(
            panel.get("panels", [])
        )


def update_overview(path, dashboard, db_uid):
    # 이전 실행에서 자동 추가된 패널만 제거
    # 기존 수동 작성 패널은 보존
    panels = [
        p for p in dashboard.get("panels", [])
        if not p.get("description", "").startswith(MANAGED)
    ]

    definitions = [
        (
            "RDS SQL Connection",
            live("rds_sql_healthy"),
            CONNECTED, "none", None,
            ["RDS SQL Connection", "RDS 접속 상태"]
        ),
        (
            "EC2 MySQL Connection",
            live("ec2_sql_healthy"),
            CONNECTED, "none", None,
            [
                "EC2 MySQL",
                "EC2 MySQL Connection",
                "EC2 MySQL 접속 상태"
            ]
        ),
        (
            "DB Replication Direction",
            live("replication_direction"),
            DIRECTION, "none", None,
            ["DB Replication Direction",
             "Replication Direction", "DB 복제 방향"]
        ),
        (
            "DB Replication Lag",
            live("replication_lag_seconds"),
            LAG, "s", LAG_STEPS,
            ["DB Replication Lag",
             "Replication Lag", "DB 복제 지연 시간"]
        ),
        (
            "Replica IO Thread",
            live("replication_io_healthy"),
            HEALTH, "none", None,
            ["Replica IO Thread", "Replication IO Healthy"]
        ),
        (
            "Replica SQL Thread",
            live("replication_sql_healthy"),
            HEALTH, "none", None,
            ["Replica SQL Thread", "Replication SQL Healthy"]
        ),
        (
            "Database Write Safety",
            write_count,
            WRITE_COUNT, "none", None,
            ["Database Write Safety", "DB 쓰기 안전성"]
        ),
        (
            "DB Collector Freshness",
            AGE,
            None, "s", AGE_STEPS,
            ["DB Collector Freshness"]
        )
    ]

    all_panels = list(walk_panels(panels))

    next_id = max(
        [p.get("id", 0) for p in all_panels],
        default=0
    ) + 1

    next_y = max(
        [
            p.get("gridPos", {}).get("y", 0)
            + p.get("gridPos", {}).get("h", 0)
            for p in panels
        ],
        default=0
    )

    missing = []

    for title, expr, values, unit, steps, aliases in definitions:
        names = {normalize(name) for name in aliases}

        matches = [
            p for p in all_panels
            if p.get("type") == "stat"
            and normalize(p.get("title", "")) in names
        ]

        if len(matches) == 1:
            p = matches[0]

            updated = stat(
                p["id"], p["title"], expr,
                0, 0,
                values=values,
                unit=unit,
                steps=steps
            )

            updated["gridPos"] = copy.deepcopy(
                p["gridPos"]
            )

            p.update(updated)

            print("UPDATE:", p["title"])

        else:
            missing.append(
                (title, expr, values, unit, steps)
            )

    if missing:
        panels.append(
            row(
                next_id,
                "Database HA / CDC Summary",
                next_y,
                MANAGED
            )
        )

        next_id += 1
        next_y += 1

        for index, item in enumerate(missing):
            title, expr, values, unit, steps = item

            panels.append(
                stat(
                    next_id,
                    title,
                    expr,
                    (index % 4) * 6,
                    next_y + (index // 4) * 4,
                    w=6,
                    values=values,
                    unit=unit,
                    steps=steps,
                    description=MANAGED
                )
            )

            next_id += 1

            print("ADD:", title)

    dashboard["panels"] = panels

    # 상세 DB Dashboard 바로가기 추가
    url = f"/d/{db_uid}"

    links = [
        link for link in dashboard.get("links", [])
        if link.get("title") != "DB 통합 모니터링"
    ]

    links.append({
        "type": "link",
        "title": "DB 통합 모니터링",
        "url": url,
        "icon": "dashboard",
        "targetBlank": False,
        "includeVars": False,
        "keepTime": True
    })

    dashboard["links"] = links

    save_json(path, dashboard)


def save_json(path, data):
    path.write_text(
        json.dumps(
            data,
            ensure_ascii=False,
            indent=2
        ) + "\n",
        encoding="utf-8"
    )

    print("SAVED:", path.relative_to(ROOT))


def main():
    overview_path, overview = find_overview()

    db = build_db_dashboard()

    save_json(DB_FILE, db)

    update_overview(
        overview_path,
        overview,
        db["uid"]
    )


if __name__ == "__main__":
    main()
