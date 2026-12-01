"""Send one safe FCM smoke-test notification through Firebase Admin SDK.

The script deliberately sends only when exactly one active device token exists
in Firestore, preventing an accidental broadcast to multiple installations.
"""
import json
import os
import sys

import firebase_admin
from firebase_admin import credentials, firestore, messaging


def main():
    raw = os.environ.get("FIREBASE_SERVICE_ACCOUNT_JSON")
    if not raw:
        raise RuntimeError("Missing FIREBASE_SERVICE_ACCOUNT_JSON GitHub Actions secret.")

    service_account = json.loads(raw)
    if not firebase_admin._apps:
        firebase_admin.initialize_app(credentials.Certificate(service_account))

    db = firestore.client(database_id="default")
    tokens = set()

    for user in db.collection("users").stream():
        devices = user.reference.collection("devices").where("active", "==", True).stream()
        for device in devices:
            token = (device.to_dict() or {}).get("fcmToken")
            if token:
                tokens.add(token)

    if not tokens:
        raise RuntimeError(
            "No active FCM device token found in Firestore. "
            "Open the app built from this feature branch while online, "
            "then run this workflow again."
        )

    if len(tokens) != 1:
        raise RuntimeError(
            f"Found {len(tokens)} active FCM device tokens. "
            "For safety, the smoke test sends only when exactly one active "
            "device token is registered."
        )

    token = next(iter(tokens))
    message = messaging.Message(
        notification=messaging.Notification(
            title="Smart Alert Hunter V2",
            body="نجح اختبار الإرسال الآلي من GitHub Actions عبر Firebase Admin SDK.",
        ),
        data={
            "type": "fcm_admin_sdk_test",
            "source": "github_actions",
        },
        android=messaging.AndroidConfig(
            priority="high",
            notification=messaging.AndroidNotification(
                channel_id="smart_alert_hunter_alerts"
            ),
        ),
        token=token,
    )

    message_id = messaging.send(message)
    print(f"FCM Admin SDK test notification sent successfully. Message ID: {message_id}")


if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        print(f"FCM Admin SDK test failed: {error}", file=sys.stderr)
        sys.exit(1)
