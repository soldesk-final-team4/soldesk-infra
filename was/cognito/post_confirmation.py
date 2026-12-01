"""Optional Cognito Post Confirmation Lambda. Only self-sign-up confirmation => MEMBER.
Configure IAM cognito-idp:AdminAddUserToGroup on the exact user pool ARN.
Do not let users select OWNER/ADMIN during registration.
"""
import boto3
client = boto3.client('cognito-idp')

def lambda_handler(event, context):
    if event.get('triggerSource') == 'PostConfirmation_ConfirmSignUp':
        client.admin_add_user_to_group(UserPoolId=event['userPoolId'], Username=event['userName'], GroupName='MEMBER')
    return event
