# Internet Log

Keeps a plain-English record of every time your internet drops: when, for how
long, and whether it was the Wi-Fi, the router or the internet service. For
Windows 10 and 11, with nothing extra to install.

![Example log with made-up data](docs/screenshot.png)

## Set it up (on each computer)

1. On this page, choose **Code**, then **Download ZIP**.
2. Right-click the downloaded file and choose **Extract All**.
3. Open the extracted folder and double-click **Install** (it may show as `Install.cmd`).
4. If Windows shows a blue warning, choose **More info**, then **Run anyway**.
5. Choose your Obsidian vault, or a folder inside it. Choose **Cancel** if you
   don't want a note.
6. Your log opens when setup finishes.

It then runs quietly and starts by itself when you sign in.

To update to a newer version or change the Obsidian folder, follow the same
steps again. Your existing log is kept.

## See your log

1. In Obsidian, open the note **Internet Log - (your computer's name)**.
2. Or double-click **My Internet Log** on your desktop for the live page.

The note updates after each drop and about once an hour while the computer is on.
Don't write in it, because your text will be replaced.

## Compare two computers (after a few days)

1. On the second computer, open the log and choose **Save a copy**.
2. Move that file to the first computer.
3. On the first computer, open its log and choose **Open the other log**.
4. Pick the file you moved.

Drops at the same moment point to the router, modem or provider. Drops on only
one computer point to that computer or where it sits.

## Remove it

1. Double-click **Uninstall** in the extracted folder.

## Good to know

- It checks every 5 seconds, so a drop of only a few seconds can be missed.
- Sleep and shutdown are not counted as drops.
- If a computer has both a network cable and Wi-Fi, it only logs a drop when the
  internet stops working altogether. Unplug the cable to test the Wi-Fi.
- Your log stays on your computer and in the vault you choose. To check the connection, it contacts
  Cloudflare, Google and Microsoft, but it never sends them your log.
