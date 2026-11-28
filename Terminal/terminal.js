(() => {
  const bridge = window.webkit.messageHandlers.pty;
  const terminal = new Xterm.Terminal({
    fontFamily: 'Menlo, monospace', fontSize: 13, lineHeight: 1.12,
    scrollback: 8000, cursorBlink: true, macOptionIsMeta: true,
    allowProposedApi: false, allowWindowOps: false,
    theme: {background: '#171819', foreground: '#ece8df', cursor: '#e99a78',
      selectionBackground: '#555046', black: '#282a2c', brightBlack: '#808281',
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
