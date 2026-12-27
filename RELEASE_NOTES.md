Sotto for Mac now shows which microphone it’s using and when you can start speaking. Bluetooth headsets can take a second or two to wake up. The indicator changes from **Waiting for mic** to **REC** when Sotto receives the first audio signal and starts saving it. The microphone name stays visible in both states.

![The indicator shows AirPods Pro beside Waiting for mic and REC. Speak when REC appears, then release the shortcut to transcribe.](https://raw.githubusercontent.com/ben-z/sotto/74b53159bc7ead8ddb8391072358024059453563/docs/images/indicator-guide.png)

To skip the Bluetooth startup delay, choose your Mac’s built-in microphone in **Settings → Microphone** and click **Save Changes**. You can keep listening through your headphones. This choice applies only to Sotto. **System default** follows the macOS input each time you record.

Releasing the shortcut before the microphone sends a signal cancels the attempt without sending audio for transcription. If no signal arrives within 10 seconds, Sotto asks you to check the input.

## Downloads

- **Sotto-0.1.17-macOS-universal.zip** runs on Apple silicon and Intel Macs with macOS 14 or later. This personal-use build is ad-hoc signed. Apple has not notarized it. macOS may ask you to approve the app and grant Microphone and Accessibility permissions again after updating.
- **Sotto-unsigned.ipa** requires signing and provisioning for iPhone or iPad with iOS 17 or later. The microphone changes apply only to Mac.

Each package has a matching `.sha256` file. To verify the Mac download, save both files in the same folder and run `shasum -a 256 -c Sotto-0.1.17-macOS-universal.zip.sha256` there.
