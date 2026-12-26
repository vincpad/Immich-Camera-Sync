# Immich Camera Sync

A macOS menu-bar app that uploads new JPGs from a Canon EOS R10 (or any camera
whose name matches the filter) to Immich as soon as the camera is plugged in over USB.

## Install

```sh
./build.sh --install
```

This builds the app, copies it to `~/Applications`, and starts it. On first launch it asks for:
- **Server URL**: for example `https://immich.example.com`
- **API key**: create one in Immich under Account Settings → API Keys (it needs asset upload permission)
- **Camera filter**: `EOS` by default, so photos from a plugged-in iPhone are never uploaded

The app adds itself to Login Items. You can turn that off from its menu.

## Use

Turn the camera on and plug it in. The menu-bar icon shows progress, and you get a
notification when the upload finishes. Photos you take while the camera is still
plugged in are uploaded too.

- Uploaded files are recorded in `~/Library/Application Support/ImmichCameraSync/uploaded.json`,
  so each photo is sent only once. Immich also rejects duplicates on its side.
- Log: `~/Library/Logs/ImmichCameraSync.log`, or **Open Log** in the menu.
- RAW files (`.CR3`/`.CR2`) are not uploaded. They are copied to `~/Pictures/EOS R10 RAWs/<date>/`
  (**Open RAW Folder** in the menu), each one only once: a RAW you delete from that folder is not copied again.
- Settings: `~/Library/Application Support/ImmichCameraSync/config.json`. Use `rawFolder` to change the RAW
  folder (an empty value turns RAW copying off) and `rawExtensions` to choose which RAW formats are copied.

## Tips

- In **Image Capture.app**, select the R10 and set "Connecting this camera opens" to **No application**,
  so Photos doesn't open and take over the camera.
- On the R10, turn off Wi-Fi and Bluetooth before you connect the USB cable.
