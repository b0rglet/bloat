# iOS TODO

## Device and service validation

- [ ] **Browser sign-in.** Complete OAuth and legacy SSO against a configured live identity provider on signed hardware. Cancel a separate attempt and relaunch the saved account from Keychain.
- [ ] **Native picker providers.** Exercise iCloud-only files, Photos downloads and picker cancellation on iPhone and iPad. Verify an encrypted attachment and its caption on a second device.
- [ ] **iPhone and iPad.** Repeat the simulator messaging test on signed hardware builds, including device verification, encrypted delivery, and session restore after relaunch. [Messaging test](ios.md#test-real-messaging)
- [ ] **iPhone Duo.** Build with the iOS 27.1+ SDK and exercise the app on a Duo simulator and on hardware. Fold, unfold, and rotate with a draft open. Check that the draft survives, navigation follows the preferred edge, and the composer and message actions stay clear of the fold, camera, and keyboard. [Duo test commands](../packages/duo_ui/README.md#running-the-tests)

## Deferred until after app testing and polish

- [ ] **Background notification delivery.** Provision an APNs-enabled build and Matrix push gateway. On a physical device, background and terminate Bloat, test muted and unmuted rooms, then tap alerts for two accounts and a thread. Repeat with production signing. [Configuration](ios.md#background-notifications)
