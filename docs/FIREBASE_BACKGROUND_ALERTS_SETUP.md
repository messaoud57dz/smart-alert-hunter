# Firebase background alerts setup (Smart Alert Hunter V2)

This feature uses anonymous Firebase Authentication + Cloud Firestore for per-installation settings and FCM tokens. A GitHub Actions scheduled worker checks the selected symbols every 15 minutes and sends push notifications through Firebase Admin SDK.

## 1. Enable Anonymous Authentication

1. Open Firebase Console and select project `smart-alert-hunter-v2`.
2. Open **Authentication → Sign-in method**.
3. Enable **Anonymous** and save.

The mobile app signs in anonymously. No email, password, or personal profile is collected.

## 2. Create Cloud Firestore

1. Open **Firestore Database** and create the database.
2. Choose a European region close to the users (for example, Belgium if offered). Firestore's database location cannot be changed later.
3. Open the **Rules** tab and publish the contents of the repository file `firestore.rules`.

The mobile app can write only its own `users/{uid}` settings and `devices/{deviceId}` token document. Alert-state documents are reserved for the trusted Admin SDK worker.

## 3. Add the Firebase Admin service account to GitHub Secrets

1. In Firebase Console open **Project settings → Service accounts**.
2. Generate a new private key for the Firebase Admin SDK.
3. In GitHub open this repository's **Settings → Secrets and variables → Actions → New repository secret**.
4. Name the secret exactly `FIREBASE_SERVICE_ACCOUNT_JSON`.
5. Paste the entire downloaded JSON key file as the secret value.

**Never commit the service-account JSON, paste it into chat, or put it in the Flutter app.** If a key is exposed, revoke it in Google Cloud IAM and create a replacement.

## 4. Test FCM sending through GitHub Actions

1. Install and open the APK built from branch `feature/firebase-background-alerts` while the phone is online. This registers the FCM token in Firestore.
2. Confirm that this is the only active device token registered in this Firebase project for the smoke test. The test intentionally refuses to send if it finds zero or more than one active token.
3. After this pull request is merged into the default branch, open **GitHub → Actions → Test FCM Admin SDK notification → Run workflow**.
4. A successful run sends one test notification through the Admin SDK to the single active device and prints the Firebase message ID in the workflow log.

This is a manual smoke test only. It does not run on a schedule, modify Firestore data, or change the app's scan settings.

## 5. Run the background monitor

1. Confirm GitHub Actions is enabled for the repository.
2. Install the APK built from branch `feature/firebase-background-alerts`.
3. Open the app while connected to the internet. The first launch creates an anonymous Firebase account and registers the phone's FCM token in Firestore.
4. In the Alerts page, enable **Continuous search for new OB zones** and turn on the bell for each coin you want monitored.
5. In GitHub open **Actions → Smart Alert Hunter V2 background monitor → Run workflow** for the first manual test.
6. After a successful run, the scheduled workflow checks every 15 minutes (GitHub may delay scheduled starts).

The worker only sends alerts for enabled symbols and active devices. It stores a per-symbol/timeframe zone key to prevent repeated notifications for the same OB. It does not place trades.

## Important behavior and limits

- The worker is hosted by GitHub Actions, not Firebase Cloud Functions, so the Firebase Spark plan does not need a scheduled Cloud Function.
- GitHub scheduled workflows are best-effort and may be delayed. This is not a guaranteed real-time market feed.
- The Python worker ports the ICT Bullish OB logic in `lib/main.dart`. If that Dart algorithm changes later, update and test the Python port too.
- The worker reads the filters synchronized by the app. The 24-hour quote-volume condition is a minimum threshold, defaulting to 500,000 USDT, and is applied consistently in the app and background monitor.
- The mobile client continues to work if cloud sync is unavailable; the local scanner and local test notification are not dependent on Firestore.
