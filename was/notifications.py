import json
import os

import boto3


def publish_reservation_approved(detail):
    event_bus = os.getenv('RESERVATION_EVENT_BUS')
    if not event_bus:
        raise RuntimeError('RESERVATION_EVENT_BUS 환경변수가 설정되지 않았습니다.')

    events = boto3.client(
        'events',
        region_name=os.getenv('AWS_REGION', 'ap-northeast-2')
    )

    response = events.put_events(
        Entries=[
            {
                'EventBusName': event_bus,
                'Source': 'sol.dining.reservation',
                'DetailType': 'ReservationApproved',
                'Detail': json.dumps(detail, ensure_ascii=False),
            }
        ]
    )

    if response.get('FailedEntryCount', 0) > 0:
        entry = response['Entries'][0]
        raise RuntimeError(
            f"EventBridge 이벤트 전송 실패: "
            f"{entry.get('ErrorCode', 'Unknown')} "
            f"{entry.get('ErrorMessage', '')}"
        )

    return response['Entries'][0].get('EventId')
