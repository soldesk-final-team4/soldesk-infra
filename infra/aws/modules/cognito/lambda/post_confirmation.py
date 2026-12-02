import boto3

client = boto3.client("cognito-idp")


def lambda_handler(event, context):

    # 신규 회원가입 인증이 완료된 경우에만 실행
    if event.get("triggerSource") == "PostConfirmation_ConfirmSignUp":

        client.admin_add_user_to_group(
            UserPoolId=event["userPoolId"],
            Username=event["userName"],
            GroupName="MEMBER"
        )

        print("MEMBER group assignment completed.")

    return event
