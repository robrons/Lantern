# Mic Check

This standalone tvOS test measures whether an explicit field click can get audio from an iPhone or iPad through Continuity. It uses its own bundle identifier and does not modify Lantern. No transcription, network client, camera capture or audio files are involved. The system connection screen may refer to Continuity Camera.

## Running the test

Open `ContinuityCheck.xcodeproj`, select the physical Apple TV, and run the ContinuityCheck scheme. On the TV, select **Search or enter website**. Allow microphone use if asked. If the device picker appears, choose your profile and confirm on the iPhone. Speak for a moment when **Listening** appears. The level bar shows input for up to four seconds. Select again to cancel early.

Repeat the click with the phone locked beside you. Try again after a few minutes of inactivity, after using and relocking the phone, and after switching away from Mic Check and returning. Test waking the TV separately. Each completed attempt stops the audio engine and requests deactivation of the audio session.

- **Sound received · Direct** means the app got non-silent audio without showing either setup prompt on this attempt.
- **Device picker** means the app needed to open the device picker. **Permission prompt** means the app requested permission but could use an existing connection.
- **Silent audio** means audio frames arrived but the app found no significant signal. **No audio frames** means the engine did not deliver usable samples during the test.
- The time runs from field selection to the first audio frame. It includes any setup and does not measure transcription latency. The signal check cannot identify speech or distinguish the speaker from background noise.

The app keeps up to 80 timestamped events in its own `Library/Caches/mic-check.log`. It does not log device names, raw audio or transcripts. The system can clear the cache. The log records picker requests but cannot observe the phone lock state or what you tapped on the phone.

## Offline checks

From this directory, run the result-label and timing checks with the local Swift compiler.

```sh
mkdir -p build
swiftc Sources/Trial.swift Tests/main.swift -o build/check-trial
build/check-trial
```

## Check the Siri Remote separately

Start the same app with the launch argument `--remote` in Xcode. Alternatively use the TV's name in the following command.

```sh
xcrun devicectl device process launch --device "Living Room" --terminate-existing com.robinronson.lantern.miccheck -- --remote
```

The tvOS keyboard opens automatically. With other microphones disconnected, hold the remote's Siri button and dictate a harmless short phrase. Release, wait for the result, then press Back. Select the field again for another run. Apple handles dictation as usual. This mode never starts a recorder, requests an iPhone connection or saves dictated text.

The test polls the available input types, current input route and input availability every 50 milliseconds while the keyboard is open, for up to two minutes. It also checks on audio route changes, interruptions and dictation callbacks. The latest run replaces `Library/Caches/remote-check.log` in this app's data container. Timing gaps matter if the OS suspends the app during dictation.

A session activation error can occur when no input is available. The app continues checking availability even if activation failed. A completed dictation without any input appearing means this app observed no usable microphone path through the TV audio session. This cannot rule out other interfaces. Conversely, an input appearing does not prove its source or that an app would receive speech samples.

### Additional checks for a connected remote

Pass these flags after `--` in the launch command above. The TV may ask for Bluetooth permission.

- `--remote --extended` runs the dictation test and also monitors the system capture device list, counts the recognized phrases and alternatives delivered by the keyboard, and checks existing Bluetooth connections for standard device and audio services. Recording and voice chat categories are checked before dictation. Only callback counts are retained for the text. A phrase arriving after the recording-end event means the app should still wait for final text.
- `--remote --accessory` checks audio availability before any keyboard opens. It uses the app's local Core Bluetooth connection to the paired remote. If the name isn't descriptive, it checks only the standard product information on a single already-connected accessory exposing battery and device information services. For an identified remote it lists the app-visible service types and counts readable fields and fields supporting incoming updates. The check ends automatically after ten seconds and writes `Library/Caches/accessory-check.log`. No dictation is needed.

Neither mode scans for nearby devices, changes pairing, subscribes to input data, reads vendor field values or writes to the remote. The service list describes only what tvOS presents to an app. A service's presence or ability to publish updates alone does not establish that it carries speech.

## Observations on Apple TV 4K (third generation), tvOS 27.2.1

With the USB-C Siri Remote paired directly to the TV, the two extended runs gave these results.

| Measurement | First run | Second run |
| --- | ---: | ---: |
| Audio input checks | 174 | 227 |
| Largest gap between checks | 73 ms | 91 ms |
| Capture microphones reported | 0 | 0 |
| Phrases returned by the system keyboard | 3 | 6 |
| Alternative wordings returned | 0 | 0 |
| Time from recording-end callback to phrase callback | 200 ms | 160 ms |

The app received text before the recording-end event in both runs. These intervals are measured between software callbacks. They exclude any delay between the physical button release and the recording-end callback. Other phrases may produce alternatives.

The record-only category returned insufficient priority. The play-and-record session had no audio input and activation returned resource unavailable. This also occurred with the keyboard closed. The separate Bluetooth check matched the remote's product information and exposed device information, battery and an unidentified service. Its one field advertised read access and no notifications or indications. The app did not read that field. The remote's human interface device service did not appear in the app-visible list.

These tests found no stream suitable for a custom speech recognizer. The tests cover interfaces available to this signed app on the tested system.
