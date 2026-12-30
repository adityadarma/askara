import AppKit
import UserNotifications
import WebKit

/// Clipboard reads and web notifications go through Askara instead of WebKit, which has no prompt
/// for either on macOS. The script replaces `Clipboard.readText/read` and `Notification` in secure
/// pages. Each call asks the native side, which applies the saved per-site choice or shows a dialog.
enum PagePermissionsScript {
    static let handlerName = "askaraPage"

    static let source = """
    (() => {
      if (!window.isSecureContext) return;
      const bridge = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.askaraPage;
      if (!bridge) return;
      const send = (message) => bridge.postMessage(message);

      if (typeof Clipboard === 'function' && Clipboard.prototype) {
        const define = (name, fn) => Object.defineProperty(Clipboard.prototype, name,
          { value: fn, writable: true, configurable: true, enumerable: true });
        const readNative = async () => {
          if (!document.hasFocus()) throw new DOMException('Document is not focused.', 'NotAllowedError');
          const reply = await send({ kind: 'clipboard' });
          if (!reply || !reply.allowed) throw new DOMException('Read permission denied.', 'NotAllowedError');
          return reply;
        };
        define('readText', async function readText() { return (await readNative()).text || ''; });
        if (typeof ClipboardItem === 'function') {
          define('read', async function read() {
            const reply = await readNative();
            const parts = {};
            if (reply.text) parts['text/plain'] = new Blob([reply.text], { type: 'text/plain' });
            if (reply.html) parts['text/html'] = new Blob([reply.html], { type: 'text/html' });
            return Object.keys(parts).length ? [new ClipboardItem(parts)] : [];
          });
        }
      }

      let permission = 'default';
      const live = new Map();
      const ids = new WeakMap();
      send({ kind: 'notificationPermission' }).then((value) => { permission = value; }, () => {});
      const newID = () => Date.now().toString(36) + Math.random().toString(36).slice(2, 10);
      const fire = (target, type) => {
        const event = new Event(type);
        const handler = target['on' + type];
        if (typeof handler === 'function') {
          try { handler.call(target, event); } catch (e) { setTimeout(() => { throw e; }); }
        }
        target.dispatchEvent(event);
      };

      class AskaraNotification extends EventTarget {
        constructor(title, options) {
          if (arguments.length === 0) {
            throw new TypeError("Failed to construct 'Notification': 1 argument required, but only 0 present.");
          }
          super();
          const o = options && typeof options === 'object' ? options : {};
          this.title = String(title);
          this.body = o.body == null ? '' : String(o.body);
          this.tag = o.tag == null ? '' : String(o.tag);
          this.lang = o.lang == null ? '' : String(o.lang);
          this.dir = o.dir == null ? 'auto' : String(o.dir);
          this.icon = o.icon == null ? '' : String(o.icon);
          this.silent = o.silent == null ? null : !!o.silent;
          this.data = o.data === undefined ? null : o.data;
          this.onclick = this.onclose = this.onerror = this.onshow = null;
          if (permission !== 'granted') {
            setTimeout(() => fire(this, 'error'), 0);
            return;
          }
          const id = newID();
          ids.set(this, id);
          live.set(id, this);
          send({ kind: 'notificationShow', id, title: this.title, body: this.body, silent: o.silent === true }).then(
            (ok) => { if (ok) { fire(this, 'show'); } else { live.delete(id); fire(this, 'error'); } },
            () => { live.delete(id); fire(this, 'error'); });
        }
        close() {
          const id = ids.get(this);
          if (id && live.delete(id)) {
            send({ kind: 'notificationClose', id });
            fire(this, 'close');
          }
        }
        static get permission() { return permission; }
        static get maxActions() { return 2; }
        static requestPermission(callback) {
          const result = send({ kind: 'notificationRequest' }).then((value) => { permission = value; return value; },
                                                                     () => permission);
          if (typeof callback === 'function') result.then(callback);
          return result;
        }
      }
      Object.defineProperty(AskaraNotification, 'name', { value: 'Notification' });
      Object.defineProperty(window, '__askaraNotificationEvent', {
        value: (id, type) => { const n = live.get(id); if (n) fire(n, type); },
      });
      Object.defineProperty(window, 'Notification', { value: AskaraNotification, writable: true, configurable: true });
    })();
    """
}

/// System notifications for pages. A click brings the tab forward and fires `click` in the page.
enum PageNotification {
    static let tabKey = "askaraPageTab"
    static let idKey = "askaraPageNotificationID"
    static let maxLivePerTab = 50

    /// IDs come from page script and end up in JavaScript run by Askara, so only plain alphanumerics pass.
    static func isValid(id: String) -> Bool {
        !id.isEmpty && id.count <= 64 && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    private static func identifier(tab: UUID, id: String) -> String { "page-\(tab.uuidString)-\(id)" }

    static func post(title: String, body: String, host: String, silent: Bool, tab: UUID, id: String) {
        let content = UNMutableNotificationContent()
        content.title = String(title.prefix(200))
        content.body = String(body.prefix(1000))
        content.subtitle = host
        if !silent { content.sound = .default }
        content.userInfo = [tabKey: tab.uuidString, idKey: id]
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: identifier(tab: tab, id: id), content: content, trigger: nil))
    }

    static func remove(tab: UUID, id: String) {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [identifier(tab: tab, id: id)])
        center.removeDeliveredNotifications(withIdentifiers: [identifier(tab: tab, id: id)])
    }
}

/// Forwards page messages without a retain cycle (WKUserContentController holds handlers strongly).
final class PageMessageHandler: NSObject, WKScriptMessageHandlerWithReply {
    weak var target: BrowserWindowController?
    init(_ target: BrowserWindowController) { self.target = target }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        MainActor.assumeIsolated {
            // A tab dragged to another window keeps its web view; messages go to the window it's in now.
            let target = (message.webView as? AskaraWebView)?.browser ?? self.target
            guard let target else { return replyHandler(nil, "Askara: window closed") }
            target.handlePageMessage(message, reply: replyHandler)
        }
    }
}
