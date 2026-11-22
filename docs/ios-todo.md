# iOS TODO

## Features

- [ ] **Browser sign-in.** Let someone on a passwordless Matrix homeserver sign in through the system browser and return to Bloat. Test successful sign-in, cancellation, and reopening the saved account from Keychain.
- [ ] **Background notifications.** Connect Apple Push Notification service (APNs) to Matrix push delivery. On a physical device, check that a message in an unmuted room produces an alert while Bloat is in the background, muted rooms respect their settings, and tapping the alert opens the right account, room, and thread.
- [ ] **Attachment picker.** Let someone choose a photo or file from the iOS composer, add a caption, and send it through the existing Matrix upload path. Test cancelling the picker without losing the draft and receiving the attachment and caption in an encrypted room.

## Device validation

- [ ] **iPhone and iPad.** Repeat the simulator messaging test on signed hardware builds, including device verification, encrypted delivery, and session restore after relaunch. [Messaging test](ios.md#test-real-messaging)
- [ ] **iPhone Duo.** Build with the iOS 27.1+ SDK and exercise the app on a Duo simulator and on hardware. Fold, unfold, and rotate with a draft open. Check that the draft survives, navigation follows the preferred edge, and the composer and message actions stay clear of the fold, camera, and keyboard. [Duo test commands](../packages/duo_ui/README.md#running-the-tests)
