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


# ---------------------------------------------------------------------
# 실무형 DB 대시보드 (요약 -> 상태 이력 -> 복제 지연 -> 성능 -> 상세)
#
# 상태 코드 (상태 이력, 복제 타일): 정상 2 / 확인 불가 1 / 이상 0
#   - 하나라도 이상이면 이상, 이상은 없고 하나라도 확인 불가면 확인 불가
#   - 수집이 15분 넘게 끊기면(live() 필터) 시계열이 사라지므로 "확인 불가"로 채운다
# 쓰기 담당 코드: RDS가 쓰기 가능이면 +1, EC2가 쓰기 가능이면 +2
#   0 = 없음, 1 = RDS, 2 = EC2, 3 = 중복 쓰기 의심, -1 = 확인 불가
# ---------------------------------------------------------------------

OK_, UNK_, BAD_ = 2, 1, 0

STATE3 = {
    OK_: ("정상", "green"),
    UNK_: ("확인 불가", "gray"),
    BAD_: ("이상", "red")
}

REPL3 = {
    OK_: ("정상", "green"),
    UNK_: ("확인 불가", "gray"),
    BAD_: ("끊김", "red")
}

WRITE_STATUS = {
    -1: ("확인 불가", "gray"),
    0: ("쓰기 불가", "red"),
    1: ("정상", "green"),
    2: ("정상", "green"),
    3: ("중복 쓰기 의심", "red")
}

WRITE_OWNER = {
    -1: ("확인 불가", "gray"),
    0: ("없음", "red"),
    1: ("RDS", "green"),
    2: ("EC2", "orange"),
    3: ("중복 쓰기 의심", "red")
}

LAG_KO = {-1: ("확인 불가", "gray")}

ERROR_KO = {
    -1: ("확인 불가", "gray"),
    0: ("없음", "green")
}

# 쓰기 가능률 색: 99.9% 이상 초록, 90% 이상 주황, 그 미만 빨강
AVAIL_STEPS = [
    (None, "red"),
    (90, "orange"),
    (99.9, "green")
]

# EC2 복제본 Name 태그 (infra/aws/modules/mysql_replica/main.tf)
REPLICA_EC2 = '{tag_Name=~".*MySQL-Replica-EC2"}'

# YACE는 CloudWatch를 5분 단위로 읽는다. 1분 간격으로 조회해
# 5분짜리 값이 스텝 사이에서 끊기지 않게 한다.
STEP = "1m"


def norm(name):
    # 지표 값 1 -> 정상(2), -1 -> 확인 불가(1), 그 외 -> 이상(0)
    # live()는 and 연산이라 괄호로 묶어야 == 보다 먼저 계산된다
    v = f"({live(name)})"
    return f"(2 * ({v} == bool 1) + ({v} == bool -1))"


def one(name):
    return f"(max({norm(name)}) or vector({UNK_}))"


def worst(names):
    parts = [
        f'label_replace({norm(n)}, "c", "{i}", "", "")'
        for i, n in enumerate(names)
    ]

    return f"(min({' or '.join(parts)}) or vector({UNK_}))"


# 양쪽 writable 값이 모두 유효할 때만 계산. 하나라도 없으면 -1
WRITER = (
    f"(max((({live('rds_writable')}) >= 0) "
    f"+ 2 * (({live('ec2_writable')}) >= 0)) or vector(-1))"
)

# 선택한 기간 중 쓰기 담당 DB가 1개 이상이었던 비율 (확인 불가 구간은 제외)
AVAILABILITY = (
    f"avg_over_time((max((({live('rds_writable')}) >= 0) "
    f"+ (({live('ec2_writable')}) >= 0)) >= bool 1)"
    f"[$__range:{STEP}]) * 100"
)

CRITICAL_ALERTS = (
    'count(ALERTS{alertstate="firing",scope="aws-db-ha",'
    'severity="critical"}) or vector(0)'
)

WARNING_ALERTS = (
    'count(ALERTS{alertstate="firing",scope="aws-db-ha",'
    'severity="warning"}) or vector(0)'
)


def tile(panel_id, title, expr, x, values, unit="none",
         steps=None, description=""):
    p = stat(
        panel_id, title, expr, x, 0,
        w=6, h=3, values=values, unit=unit,
        steps=steps, description=description
    )

    p["fieldConfig"]["defaults"]["noValue"] = "확인 불가"
    p["options"]["text"] = {"valueSize": 32}

    return p


def small_stat(panel_id, title, expr, x, y, w, values=None,
               unit="none", steps=None, description=""):
    p = stat(
        panel_id, title, expr, x, y,
        w=w, h=3, values=values, unit=unit,
        steps=steps, description=description
    )

    p["fieldConfig"]["defaults"]["noValue"] = "확인 불가"

    return p


def availability_panel(panel_id, x, y):
    p = stat(
        panel_id, "쓰기 가능률 (선택한 기간)", AVAILABILITY,
        x, y, w=6, h=6, unit="percent", steps=AVAIL_STEPS,
        description=(
            "선택한 기간 중 쓰기 가능한 DB가 1개 이상이던 비율. "
            "수집이 끊겨 확인할 수 없던 구간은 계산에서 제외한다."
        )
    )

    d = p["fieldConfig"]["defaults"]
    d.pop("decimals")
    d["noValue"] = "확인 불가"
    p["options"]["text"] = {"valueSize": 44}

    return p


def timeline(panel_id, title, rows, x, y, w, h,
             values, overrides=None, description=""):
    targets = [
        {
            "refId": chr(65 + i),
            "datasource": DATASOURCE,
            "editorMode": "code",
            "expr": expr,
            "instant": False,
            "range": True,
            "interval": STEP,
            "legendFormat": name
        }
        for i, (name, expr) in enumerate(rows)
    ]

    field_overrides = [
        {
            "matcher": {"id": "byName", "options": name},
            "properties": [{
                "id": "mappings",
                "value": value_mapping(mapping)
            }]
        }
        for name, mapping in (overrides or {}).items()
    ]

    return {
        "id": panel_id,
        "type": "state-timeline",
        "title": title,
        "description": description,
        "datasource": DATASOURCE,
        "gridPos": {"x": x, "y": y, "w": w, "h": h},
        "targets": targets,
        "fieldConfig": {
            "defaults": {
                "color": {"mode": "thresholds"},
                "thresholds": thresholds(),
                "mappings": value_mapping(values),
                "custom": {
                    "fillOpacity": 70,
                    "lineWidth": 0
                }
            },
            "overrides": field_overrides
        },
        "options": {
            "mergeValues": True,
            "showValue": "auto",
            "alignValue": "center",
            "rowHeight": 0.85,
            "legend": {"showLegend": False},
            "tooltip": {"mode": "single", "sort": "none"}
        }
    }


def chart(panel_id, title, series, x, y, w, h, unit,
          vmax=None, soft_max=None, line=None, line_color="orange",
          by_threshold=None, description=""):
    # series: [(expr, legend, fixed_color)]
    # line: 점선으로 표시할 기준값
    # by_threshold: 값에 따라 선 색을 바꿀 때의 단계
    single = len(series) == 1

    targets = [
        {
            "refId": chr(65 + i),
            "datasource": DATASOURCE,
            "editorMode": "code",
            "expr": expr,
            "instant": False,
            "range": True,
            "interval": STEP,
            "legendFormat": legend
        }
        for i, (expr, legend, _) in enumerate(series)
    ]

    defaults = {
        "unit": unit,
        "min": 0,
        "custom": {
            "drawStyle": "line",
            "lineWidth": 2,
            "fillOpacity": 12 if single else 0,
            "showPoints": "never",
            "spanNulls": False,
            "gradientMode": "none",
            "thresholdsStyle": {"mode": "off"}
        }
    }

    if vmax is not None:
        defaults["max"] = vmax

    if soft_max is not None:
        defaults["custom"]["axisSoftMax"] = soft_max

    overrides = []

    if by_threshold:
        defaults["color"] = {"mode": "thresholds"}
        defaults["thresholds"] = thresholds(by_threshold)
        defaults["custom"]["gradientMode"] = "scheme"
        defaults["custom"]["thresholdsStyle"] = {"mode": "dashed"}
    elif single:
        # 범례가 {{label}} 템플릿이라 이름으로 override를 걸 수 없다
        defaults["color"] = {
            "mode": "fixed",
            "fixedColor": series[0][2]
        }
    else:
        defaults["color"] = {"mode": "palette-classic"}

        for _, legend, color in series:
            overrides.append({
                "matcher": {"id": "byName", "options": legend},
                "properties": [{
                    "id": "color",
                    "value": {"mode": "fixed", "fixedColor": color}
                }]
            })

    if line is not None and not by_threshold:
        defaults["thresholds"] = thresholds([
            (None, "green"),
            (line, line_color)
        ])
        defaults["custom"]["thresholdsStyle"] = {"mode": "dashed"}

    return {
        "id": panel_id,
        "type": "timeseries",
        "title": title,
        "description": description,
        "datasource": DATASOURCE,
        "gridPos": {"x": x, "y": y, "w": w, "h": h},
        "targets": targets,
        "fieldConfig": {
            "defaults": defaults,
            "overrides": overrides
        },
        "options": {
            "legend": {
                "showLegend": True,
                "displayMode": "list",
                "placement": "bottom",
                "calcs": ["lastNotNull"]
            },
            "tooltip": {"mode": "multi", "sort": "none"}
        }
    }


def section(panel_id, title, y, panels=None):
    r = row(panel_id, title, y)

    if panels is not None:
        r["collapsed"] = True
        r["panels"] = panels

    return r


def build_db_dashboard():
    rds = "aws_rds_{}_average"
    rds_legend = "{{dimension_DBInstanceIdentifier}}"

    summary = [
        tile(
            1, "쓰기 상태", WRITER, 0, WRITE_STATUS,
            description="쓰기 가능한 DB가 정확히 1개일 때 정상"
        ),
        tile(
            2, "쓰기 담당 DB", WRITER, 6, WRITE_OWNER,
            description="지금 쓰기를 받는 DB. EC2는 장애 전환 상태"
        ),
        tile(
            3, "복제",
            worst([
                "replication_channel",
                "replication_io_healthy",
                "replication_sql_healthy"
            ]),
            12, REPL3,
            description="복제 채널, IO 스레드, SQL 스레드가 모두 정상일 때 정상"
        ),
        tile(
            4, "복제 지연",
            live("replication_lag_seconds"),
            18, LAG_KO, unit="suffix:초", steps=LAG_STEPS,
            description="5초 이상 주황, 30초 이상 빨강"
        )
    ]

    history = timeline(
        5, "상태 이력",
        [
            ("RDS", worst(["rds_status_code", "rds_sql_healthy"])),
            ("EC2 MySQL", worst([
                "ec2_container_running", "ec2_sql_healthy"
            ])),
            ("복제", worst([
                "replication_channel",
                "replication_io_healthy",
                "replication_sql_healthy"
            ])),
            ("쓰기 담당", WRITER)
        ],
        0, 3, 24, 6,
        values=STATE3,
        overrides={"복제": REPL3, "쓰기 담당": WRITE_OWNER},
        description=(
            "RDS: 인스턴스 상태 + SQL 접속, EC2 MySQL: 컨테이너 + SQL 접속, "
            "복제: 채널 + IO/SQL 스레드. 수집이 끊긴 구간은 확인 불가."
        )
    )

    lag = chart(
        6, "복제 지연",
        [(
            f"({live('replication_lag_seconds')}) >= 0",
            "복제 지연", None
        )],
        0, 9, 18, 6, "suffix:초",
        soft_max=10, by_threshold=[
            (None, "green"), (5, "orange"), (30, "red")
        ]
    )

    rds_perf = [
        chart(
            9, "CPU 사용률",
            [(rds.format("cpuutilization"), rds_legend, "blue")],
            0, 16, 8, 5, "percent", vmax=100,
            line=80
        ),
        chart(
            10, "연결 수",
            [(rds.format("database_connections"), rds_legend, "blue")],
            8, 16, 8, 5, "none"
        ),
        chart(
            11, "읽기 · 쓰기 지연",
            [
                (rds.format("read_latency"), "읽기", "blue"),
                (rds.format("write_latency"), "쓰기", "purple")
            ],
            16, 16, 8, 5, "s"
        ),
        chart(
            12, "읽기 · 쓰기 IOPS",
            [
                (rds.format("read_iops"), "읽기", "blue"),
                (rds.format("write_iops"), "쓰기", "purple")
            ],
            0, 21, 8, 5, "iops"
        ),
        chart(
            13, "여유 메모리",
            [(rds.format("freeable_memory"), rds_legend, "blue")],
            8, 21, 8, 5, "bytes"
        ),
        chart(
            14, "남은 저장공간",
            [(rds.format("free_storage_space"), rds_legend, "blue")],
            16, 21, 8, 5, "bytes"
        )
    ]

    ec2_perf = [
        chart(
            16, "CPU 사용률",
            [(
                "aws_ec2_cpuutilization_average" + REPLICA_EC2,
                "{{tag_Name}}", "blue"
            )],
            0, 27, 12, 5, "percent", vmax=100,
            line=80
        ),
        chart(
            17, "네트워크 수신 · 송신",
            [
                (
                    "aws_ec2_network_in_sum" + REPLICA_EC2 + " / 300",
                    "수신", "blue"
                ),
                (
                    "aws_ec2_network_out_sum" + REPLICA_EC2 + " / 300",
                    "송신", "purple"
                )
            ],
            12, 27, 12, 5, "Bps"
        )
    ]

    detail = [
        timeline(
            19, "구성 요소별 상태",
            [
                ("RDS 인스턴스", one("rds_status_code")),
                ("RDS SQL 접속", one("rds_sql_healthy")),
                ("EC2 컨테이너", one("ec2_container_running")),
                ("EC2 SQL 접속", one("ec2_sql_healthy")),
                ("복제 채널", one("replication_channel")),
                ("복제 IO 스레드", one("replication_io_healthy")),
                ("복제 SQL 스레드", one("replication_sql_healthy"))
            ],
            0, 33, 24, 8,
            values=STATE3
        ),
        small_stat(
            20, "마지막 수집 후 경과", AGE, 0, 41, 6,
            unit="s", steps=AGE_STEPS,
            description="5분 안팎이 정상. 15분을 넘으면 위 화면은 확인 불가로 바뀐다."
        ),
        small_stat(
            21, "위험 알림 (DB)", CRITICAL_ALERTS, 6, 41, 6,
            steps=[(None, "gray"), (0, "green"), (1, "red")]
        ),
        small_stat(
            22, "경고 알림 (DB)", WARNING_ALERTS, 12, 41, 6,
            steps=[(None, "gray"), (0, "green"), (1, "orange")]
        ),
        small_stat(
            23, "복제 IO 오류", live("replication_io_error"),
            18, 41, 3, values=ERROR_KO, steps=ERROR_STEPS
        ),
        small_stat(
            24, "복제 SQL 오류", live("replication_sql_error"),
            21, 41, 3, values=ERROR_KO, steps=ERROR_STEPS
        )
    ]

    panels = (
        summary
        + [history, lag, availability_panel(7, 18, 9)]
        + [section(8, "RDS 성능", 15)]
        + rds_perf
        + [section(15, "EC2 MySQL 복제본", 26)]
        + ec2_perf
        + [section(18, "상세 보기", 32, detail)]
    )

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
        "graphTooltip": 1,
        "refresh": "1m",
        "time": {
            "from": "now-3h",
            "to": "now"
        },
        "links": [{
            "type": "link",
            "title": "서비스 현황",
            "url": "/d/sol-aws-overview",
            "icon": "dashboard",
            "targetBlank": False,
            "includeVars": False,
            "keepTime": True
        }],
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
