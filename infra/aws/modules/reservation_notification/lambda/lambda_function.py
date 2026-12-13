import os
import logging
from uuid import UUID
from html import escape
from urllib.parse import urlsplit
from email.utils import formataddr

import boto3

log = logging.getLogger()
log.setLevel(logging.INFO)

cognito = boto3.client("cognito-idp")
ses = boto3.client("ses")


def lambda_handler(event, context):
    detail = event["detail"]

    if (
        event.get("source") != "sol.dining.reservation"
        or event.get("detail-type") != "ReservationApproved"
        or detail.get("previous_status") != "PENDING"
        or detail.get("status") != "APPROVED"
    ):
        return {"skipped": True}

    event_id = str(UUID(detail["event_id"]))
    member_sub = str(UUID(detail["member_sub"]))

    users = cognito.list_users(
        UserPoolId=os.environ["COGNITO_USER_POOL_ID"],
        Filter=f'sub = "{member_sub}"',
    )["Users"]

    if len(users) != 1 or not users[0].get("Enabled"):
        raise ValueError("Member not found or disabled")

    attributes = {
        item["Name"]: item["Value"]
        for item in users[0]["Attributes"]
    }

    if attributes.get("email_verified") != "true" or not attributes.get("email"):
        raise ValueError("Verified email required")

    homepage_url = os.environ["HOMEPAGE_URL"]
    parsed_url = urlsplit(homepage_url)

    if parsed_url.scheme != "https" or not parsed_url.netloc:
        raise ValueError("HTTPS homepage required")

    fields = (
        "reservation_id",
        "restaurant",
        "menu",
        "visit_date",
        "visit_time",
        "guests",
        "total",
    )
    labels = (
        "예약번호",
        "식당명",
        "메뉴",
        "방문일",
        "방문시간",
        "인원",
        "예상금액(원)",
    )

    rows = [
        f"{label}: {detail[field]}"
        for label, field in zip(labels, fields)
    ]

    subject = "[SOL Dining] 예약이 확정되었습니다."
    text_body = subject + "\n" + "\n".join(rows) + "\n" + homepage_url

    html_body = "<h2>" + escape(subject) + "</h2><ul>"
    html_body += "".join(
        "<li>" + escape(row) + "</li>"
        for row in rows
    )
    html_body += (
        '<li><a href="'
        + escape(homepage_url, quote=True)
        + '">예약 홈페이지에서 확인하기</a></li></ul>'
    )

    log.info("SES sender=%s request_id=%s", os.environ["SES_FROM_EMAIL"], context.aws_request_id)
    result = ses.send_email(
        Source=formataddr(("솔다이닝", os.environ["SES_FROM_EMAIL"])),
        ReplyToAddresses=[os.environ["SES_REPLY_TO"]],
        ReturnPath=os.environ["SES_RETURN_PATH"],
        Destination={"ToAddresses": [attributes["email"]]},
        Message={
            "Subject": {"Data": subject, "Charset": "UTF-8"},
            "Body": {
                "Text": {"Data": text_body, "Charset": "UTF-8"},
                "Html": {"Data": html_body, "Charset": "UTF-8"},
            },
        },
    )

    log.info(
        "event_id=%s reservation_id=%s ses_message_id=%s",
        event_id,
        detail["reservation_id"],
        result["MessageId"],
    )

    return {"message_id": result["MessageId"]}