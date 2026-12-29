# Changelog

## 0.1.1

- When the app was left just as the first events of a launch were being sent, those events could be stored with times that were wrong by up to half of what the connection took to open. Their order was right.

## 0.1.0

First release.

- `Moblog.start`, six levels, `captureError`, `setUser`, `setAttributes`, `flush`, `setEnabled`.
- Events are on the phone's disk milliseconds after they are logged, and sent when there is a network, once: up to 10 MB and 7 days wait. Their times are right even when the phone's clock isn't.
- Sessions, and crashes as `fatal` events, which iOS reports when the app is opened again, beside another crash reporter if the app has one.
- `newTrace()` and `sessionId`, so that a server's events join the app's session.
- Values with a sensitive name (`password`, `access_token`…) are masked before they are written; `beforeSend` changes or drops the rest.
- A privacy manifest, for the App Store's questions.
- iOS 16 and later, Xcode 16 and later. It adds under 300 KB to an app before the store compresses it, and has no dependencies.
