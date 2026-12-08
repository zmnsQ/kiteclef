/**
 * Move the existing interactive session DOM into an empty, same-origin window.
 * No new WebRTC instance, browser-side session, credentials, or content URL.
 */
export function createRemoteWindow(host, surface, {
  usable, beforeMove, moved, failed, fallback,
}) {
  const owner = surface.ownerDocument;
  const anchor = owner.createComment('remote-window-home');
  surface.before(anchor);
  let floating, generation = 0, opening = false;

  function restore({ close = true, focus = false } = {}) {
    generation++;
    opening = false;
    if (!floating) return;
    const { win, onPageHide } = floating;
    floating = null;
    try { win.removeEventListener('pagehide', onPageHide); } catch {}
    beforeMove();
    anchor.after(surface);
    moved(owner, null, focus);
    if (close) {
      try { win.close(); } catch {}
    }
  }

  async function start(mode) {
    if (!usable() || opening || floating) return;
    opening = true;
    const attempt = ++generation;
    let win;
    try {
      if (mode === 'pip') {
        const pip = host.documentPictureInPicture;
        if (!pip?.requestWindow) throw new Error('Document PiP unavailable');
        win = await pip.requestWindow({ width: 820, height: 520 });
      } else {
        // Synchronous call on the same user click. Do not navigate to /app/.
        win = host.open('', '_blank', 'popup,width=1024,height=660,resizable=yes');
      }
      if (!win) throw new Error('Window blocked');
      if (generation !== attempt || !usable()) {
        win.close();
        return;
      }
      const doc = win.document;
      if (doc.URL !== 'about:blank' || !doc.body) throw new Error('Unexpected window origin');
      if (mode === 'popup') win.opener = null;
      doc.title = '远程画面 · Kiteclef';
      doc.documentElement.lang = owner.documentElement.lang;
      doc.documentElement.classList.add('remote-window-document');
      const viewport = doc.createElement('meta');
      viewport.name = 'viewport';
      viewport.content = 'width=device-width, initial-scale=1, viewport-fit=cover';
      doc.head.append(viewport);
      for (const style of owner.querySelectorAll('link[rel="stylesheet"]')) {
        const url = new URL(style.href);
        if (url.origin !== host.location.origin) continue;
        const link = doc.createElement('link');
        link.rel = 'stylesheet';
        link.href = url.href;
        doc.head.append(link);
      }

      // Rehome before the child navigates or disappears, even via its title bar.
      const onPageHide = () => {
        if (floating?.win === win) restore({ close: false, focus: true });
      };
      win.addEventListener('pagehide', onPageHide);
      floating = { win, onPageHide };
      beforeMove();
      doc.body.append(surface);
      moved(doc, mode, true);
    } catch {
      const shouldReport = generation === attempt && usable();
      if (win && floating?.win === win) restore();
      else {
        try { win?.close(); } catch {}
      }
      if (shouldReport) {
        if (mode === 'popup') fallback();
        else failed('无法开启交互小窗，可尝试「分离窗口」或「全屏」。');
      }
    } finally {
      if (generation === attempt) opening = false;
    }
  }

  return { start, restore };
}
