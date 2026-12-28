# Both Bars

The Mac's Dock only shows on one screen at a time. Both Bars adds a matching bar to every other screen.

- Shows the apps you keep in the Dock, then anything else that is open. A dot means the app is running.
- An app you open from a bar opens on that screen. An app you open from the real Dock opens on the Dock's screen.
- Right-click an icon to open, hide or quit the app.
- If the Dock moves to another screen, the bars swap places.
- Uses Liquid Glass on macOS 26 and newer.

## Build it

You need Xcode and macOS 14 or newer.

```bash
zsh build.sh
```

Move `Both Bars.app` to your Applications folder and open it.

## Permission

Opening apps on the screen you clicked needs **System Settings > Privacy & Security > Accessibility**. The bar works without it, but windows open wherever the app decides. You may have to turn it on again after rebuilding.

## Good to know

- Windows that are already open stay where they are.
- Maximized windows can sit behind the bar, because only the real Dock can reserve space.
- The settings and Quit are in the menu bar icon.
