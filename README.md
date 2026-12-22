# rcGPT

A native macOS SwiftUI configuration app for an AI chat assistant. It stores a system prompt locally, previews replies with Apple Foundation Models, uses recent BlueBubbles chat history as reply context, searches recent message text across chats, and creates images with Apple’s interactive Image Playground.

## Build

Requires Xcode 27 and macOS 27 SDK or newer.

```sh
./build-app.sh
open build/rcGPT.app
```

## Disable SIP
Restart your computer in Recovery mode.
Launch Terminal from the Utilities menu.
Run the command `csrutil disable`.
Restart your computer.
Open Terminal.
Run the command `sudo nvram boot-args="-arm64e_preview_abi"`.
Restart.


## BlueBubbles setup

1. Install and sign in to BlueBubbles Server on the Mac account that owns the iMessage account.
2. In rcGPT, enter the BlueBubbles server URL and password, then test the connection.
3. Start the webhook listener. The server password is kept in Keychain.
4. In BlueBubbles Server → API & Webhooks, add a webhook for **New Messages**, **Message Updates**, and **Participant Added** with the URL shown in rcGPT (default `http://127.0.0.1:8000/`). Participant Added lets rcGPT leave a blocked group if it is added again.
5. Enable “Open rcGPT when this user logs in” so it can receive webhooks while that user session is locked.

## WhatsApp setup (via GOWA)

rcGPT also supports WhatsApp 1:1 and group chats on macOS using [GOWA (`aldinokemal/go-whatsapp-web-multidevice`)](https://github.com/aldinokemal/go-whatsapp-web-multidevice) instead of `rizrmd/whatsapp-web-api` (which lacks group chat `@g.us` sending, chat/message history endpoints, and local file uploads, and requires PostgreSQL).

1. Run GOWA on your Mac with webhooks pointed at rcGPT (default port `8001`):
   ```sh
   ./whatsapp rest --port=3000 --webhook="http://127.0.0.1:8001/"
   ```
2. In rcGPT → **Connection**, enter the GOWA server URL (default `http://localhost:3000`), optional Device ID / Basic Auth credentials, and webhook port (`8001`).
3. Click **Test**, **Pair QR** (if not yet linked in WhatsApp → Linked Devices), and **Start**.

## iPhone remote

The Xcode project includes an iOS 16+ target named **rcGPTe**. Build and install it from Xcode on your iPhone. Its Messages tab has an iMessage-style thread list and bubbles for sending manual texts, generating and sending images, asking the Mac assistant for a draft, blacklisting chats, resetting context, editing/excluding context messages, and exporting a thread. Assistant, search, activity, and settings tabs expose the Mac model, BlueBubbles, analytics, moderation, AI prompt and knowledge, read receipts, login startup, and sleep controls. The Mac app starts an authenticated control API on port `8765`; its access token is shown in the Mac app’s Connection settings.

## Standalone Apple Watch remote

The **rcGPTe Watch App** target is an independent watchOS 27+ app. It connects directly to the Mac’s authenticated control API and does not require the iPhone app or an iPhone companion app. It provides a conversation and transcript browser, manual text messaging with the automatic prefix explicitly disabled, chat blacklisting, and per-conversation context reset. Put the watch and Mac on the same Wi-Fi network. In the watch app’s Connection screen, enter `http://<mac-local-ip>:8765` (or the Mac’s `.local` hostname) and the access token shown in the Mac app’s Connection settings. Allow rcGPT local-network access in macOS when prompted. The API uses HTTP for this local connection, so keep it on a trusted network and do not forward port 8765 to the public internet.

The Mac Settings screen has a Group chat blocklist editor. Blocking a group sends `rcGPT is not suitable for this chat.` and leaves the group; subscribing to Participant Added makes rcGPT leave again if re-added. Group leaving requires BlueBubbles Private API Helper.

For secure iPhone access away from home, install and sign in to [Tailscale](https://tailscale.com/download) on the Mac and iPhone, keep rcGPT running on the Mac, and run `tailscale serve --bg 8765` there. Enter the Mac's Tailscale HTTPS name (shown by `tailscale status`) and the token in rcGPT Remote. Tailscale Serve keeps this service private to your tailnet. The standalone watch app uses the Mac’s local network address. The Mac must stay powered on, awake, and online; the app's keep-awake setting prevents idle sleep while automation is enabled, but cannot prevent manually initiated sleep or a closed MacBook lid.

BlueBubbles documents the `new-message` event and `/api/v1/message/text` endpoint used here in its [REST API & Webhooks guide](https://docs.bluebubbles.app/server/developer-guides/rest-api-and-webhooks) and [webhook server example](https://docs.bluebubbles.app/server/developer-guides/simple-web-server-for-webhooks/python-web-server).

The BlueBubbles webhook listener binds to loopback, so BlueBubbles Server and rcGPT need to run in the same macOS user session on the same Mac. The authenticated remote-control API listens on the Mac’s network interfaces for the standalone watch app. The webhook must be manually added in BlueBubbles. The login item runs only in the user account where it is enabled; a sleeping or powered-off Mac cannot process messages. Auto-replies are generated for all incoming messages delivered to the configured webhook, including group chats. rcGPT can mark chats read after replying (requires the BlueBubbles Private API Helper) and shows read status for outgoing messages when Message Updates are subscribed.

Set the **Appeal & remote-command phone number** in Mac Settings to choose who can use remote commands. Send `!sleep` from that number to turn off rcGPT's idle sleep assertion and run the bundled Automator workflow to turn off Vorssaint Keep Awake. The workflow is a recorded UI toggle sequence, so use it while the Keep Awake controls it toggles are on. Send `!lock` from the same number to lock the Mac screen. Other senders cannot trigger either command; leaving the setting blank disables both commands. macOS may require rcGPT/Automator accessibility permission for the recorded clicks and screen lock shortcut.

The app is organized into Overview, Messages, Assistant, and Connection sections. The Messages browser searches up to the latest 1,000 messages, exports search results as CSV, and lets you edit or exclude individual messages from AI context. Blacklisting a sender suppresses AI replies and sends an appeal notice instead. Automatic replies include up to 30 recent messages from the triggering conversation unless context has been reset. Incoming requests containing phrases like “generate an image,” “make a picture,” or “draw me” open Image Playground and automatically send the generated PNG to that chat. Requests for an Apple Watch face create a Photos face package in the `.watchface` format and send it as an attachment; open the attachment on an iPhone and add it in the Apple Watch app.

Automatic replies can analyze incoming image attachments and videos up to 30 seconds by passing the image or sampled video frames to Apple Foundation Models. Videos are represented by up to six chronological frames and analyzed as a continuous clip. The assistant focuses on visible subjects and actions, and considers text or bold styling only when it is actually visible and relevant.

Group chats accept `!responsiveness always` or `!responsiveness called` to choose whether rcGPT replies to every message or only messages that mention rcGPT. `!context never`, `!context 15`, and `!context after` control group chat deletion: keep the chat, delete the chat after 15 minutes of inactivity (resetting the timer on each new message), or delete the chat as soon as a message arrives. There are no defaults: both settings must be explicitly chosen in each group before rcGPT answers regular messages. Until then, rcGPT repeats the separate command guide whenever someone messages the group. The general welcome message does not list these commands. `!Reset!` always resets AI conversation context and is excluded from chat deletion.

While automation is enabled, rcGPT can ask macOS to prevent idle system sleep so its webhook listener can continue running. The signed-in session can receive messages while the screen is locked. macOS suspends the app during actual system sleep, so it cannot reply until the Mac wakes; closing a MacBook lid or manually choosing Sleep can suspend it. The Mac must remain powered on and connected to the network for message delivery.

Image Playground runs through Apple’s interactive sheet. Automatic image and watch face requests need rcGPT open in the signed-in macOS session; Accessibility permission lets rcGPT accept a finished image and send it to the requesting chat.
