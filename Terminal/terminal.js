(() => {
  const bridge = window.webkit.messageHandlers.pty;
  const open = (url) => bridge.postMessage({kind:'open', url});
  const terminal = new Xterm.Terminal({
    fontFamily: 'Menlo, monospace', fontSize: 13, lineHeight: 1.12,
    scrollback: 8000, cursorBlink: true, macOptionIsMeta: true,
    allowProposedApi: false, allowWindowOps: false,
    // Links a program marks itself (OSC 8) open in the browser too; Hiterminal opens only web addresses.
    linkHandler: {activate: (event, url) => open(url), allowNonHttpProtocols: false},
    theme: {background: '#1e1e1e', foreground: '#e5e5e5', cursor: '#a6a6a6',
      selectionBackground: '#464646', black: '#282a2c', brightBlack: '#808281',
      red: '#ed8d85', green: '#a2c99c', yellow: '#e7c284', blue: '#96b9dc',
      magenta: '#c2a0d0', cyan: '#8cc8c7', white: '#e9e6df'}
  });
  const fit = new Xterm.FitAddon();
  terminal.loadAddon(fit);
  const host = document.getElementById('terminal');
  terminal.open(host);
  const resize = () => {
    if (host.clientWidth < 40 || host.clientHeight < 25) return;
    fit.fit();
    bridge.postMessage({kind:'resize', cols:terminal.cols, rows:terminal.rows});
  };
  // Web addresses in the output are links: hover underlines one, a click opens it in the browser.
  const REACH = 6;
  terminal.registerLinkProvider({
    provideLinks(y, callback) {
      const buffer = terminal.buffer.active, cols = terminal.cols, target = y - 1;
      const from = Math.max(0, target - REACH), to = Math.min(buffer.length - 1, target + REACH);
      const rows = [];
      for (let index = from; index <= to; index++) {
        const line = buffer.getLine(index), chars = [];
        for (let x = 0; x < cols; x++) {
          const cell = line && line.getCell(x);
          chars.push(!cell ? ' ' : cell.getWidth() === 0 ? '' : (cell.getChars() || ' '));
        }
        rows.push({chars, wrapped: !!(line && line.isWrapped)});
      }
      const links = TerminalLinks.find(rows, cols, target - from).map(link => ({
        text: link.url,
        range: {start: {x: link.start.x, y: link.start.row + from + 1}, end: {x: link.end.x, y: link.end.row + from + 1}},
        decorations: {pointerCursor: true, underline: true},
        activate: (event, url) => open(url),
        hover: () => { host.title = 'Click to open ' + link.url; },
        leave: () => { host.title = ''; }
      }));
      callback(links.length ? links : undefined);
    }
  });
  host.addEventListener('focusin', () => bridge.postMessage({kind:'focus'}));
  host.addEventListener('pointerdown', () => bridge.postMessage({kind:'focus'}));
  terminal.onData(text => bridge.postMessage({kind:'input', text}));
  new ResizeObserver(resize).observe(host);
  window.cwTerminal = {
    write: (data) => new Promise(resolve => terminal.write(Uint8Array.from(atob(data), c => c.charCodeAt(0)), resolve)),
    focus: () => terminal.focus()
  };
  resize();
  bridge.postMessage({kind:'ready'});
})();
