const terminal = new Terminal({fontSize: 14, scrollback: 2000, cursorBlink: true,
    theme: {background: '#13202b', foreground: '#e1edf0'}});
terminal.open(document.getElementById('terminal'));
terminal.onData(text => Phone.input(text));
window.output = base64 => terminal.write(Uint8Array.from(atob(base64), c => c.charCodeAt(0)));
function fit() {
    const cell = document.querySelector('.xterm-screen');
    if (!cell || !cell.clientWidth || !cell.clientHeight) return;
    const cols = Math.max(10, Math.floor(innerWidth * terminal.cols / cell.clientWidth));
    const rows = Math.max(2, Math.floor(innerHeight * terminal.rows / cell.clientHeight));
    terminal.resize(cols, rows);
    Phone.resize(cols, rows);
}
window.onresize = fit;
requestAnimationFrame(fit);
