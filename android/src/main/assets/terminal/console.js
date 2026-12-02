const sessions = new Map();
let selected = 0;
let fontSize = 14;

function ensureSession(id) {
    let entry = sessions.get(id);
    if (!entry) {
        const element = document.createElement('div');
        element.style.height = '100%';
        element.hidden = true;
        document.getElementById('terminal').appendChild(element);
        const term = new Terminal({fontSize, scrollback: 2000, cursorBlink: true,
            theme: {background: '#13202b', foreground: '#e1edf0'}});
        term.open(element);
        entry = {element, term, replaying: false};
        term.onData(text => { if (!entry.replaying) Phone.input(id, text); });
        sessions.set(id, entry);
    }
    return entry;
}

function selectSession(id, focusKeyboard) {
    const entry = ensureSession(id);
    for (const [key, item] of sessions) item.element.hidden = key !== id;
    selected = id;
    if (focusKeyboard) entry.term.focus();
    requestAnimationFrame(fit);
}

function freezeSessions() {
    for (const {term} of sessions.values()) {
        term.options.disableStdin = true;
        term.blur();
    }
}

function cursorKey(id, suffix) {
    const entry = sessions.get(id);
    if (entry) Phone.input(id, '\x1b' + (entry.term.modes.applicationCursorKeysMode ? 'O' : '[') + suffix);
}

function removeSession(id) {
    const entry = sessions.get(id);
    if (!entry) return;
    entry.term.dispose();
    entry.element.remove();
    sessions.delete(id);
    if (selected === id) selected = 0;
}

function output(id, base64, replay) {
    const entry = sessions.get(id);
    if (!entry) return;
    const bytes = Uint8Array.from(atob(base64), c => c.charCodeAt(0));
    if (replay) {
        entry.replaying = true;
        entry.term.write(bytes, () => { entry.replaying = false; });
    } else {
        entry.term.write(bytes);
    }
}

function pasteText(id, base64, enter) {
    const entry = sessions.get(id);
    if (!entry) return;
    // Apply pending terminal modes (including bracketed paste) before sending text.
    entry.term.write('', () => {
        if (sessions.get(id) !== entry || selected !== id || entry.term.options.disableStdin) return;
        if (base64) entry.term.paste(new TextDecoder().decode(Uint8Array.from(atob(base64), c => c.charCodeAt(0))));
        if (enter) Phone.input(id, '\r');
    });
}

function readableOutput(id) {
    if (id !== selected || !sessions.has(id)) return null;
    const buffer = sessions.get(id).term.buffer.active;
    const parts = [];
    let size = 0, wrapped = false;
    for (let i = buffer.length - 1; i >= 0; i--) {
        const line = buffer.getLine(i);
        // Drop empty cells (including padding before a wrapped wide glyph).
        // xterm retains spaces that the terminal actually printed.
        const text = line.translateToString(true);
        if (!parts.length && !text && !line.isWrapped) continue;
        const part = text + (parts.length && !wrapped ? '\n' : '');
        if (size + part.length > 65536) return {text: parts.reverse().join(''), truncated: true};
        parts.push(part);
        size += part.length;
        wrapped = line.isWrapped;
    }
    return {text: parts.reverse().join(''), truncated: false};
}

function setTerminalFont(size) {
    fontSize = size;
    for (const entry of sessions.values()) entry.term.options.fontSize = size;
    requestAnimationFrame(fit);
}

function fit() {
    const entry = sessions.get(selected);
    if (!entry) return;
    const screen = entry.element.querySelector('.xterm-screen');
    const viewport = entry.element.querySelector('.xterm-viewport');
    if (!screen || !viewport) return;
    const bounds = screen.getBoundingClientRect();
    // xterm's viewport height follows its current row count. Measure the host element
    // to discover how many rows the Android window actually has room for.
    const width = entry.element.clientWidth - (viewport.offsetWidth - viewport.clientWidth);
    const height = entry.element.clientHeight;
    if (!bounds.width || !bounds.height || width <= 0 || height <= 0) return;
    const cols = Math.min(500, Math.max(10, Math.floor(width * entry.term.cols / bounds.width)));
    const rows = Math.min(300, Math.max(2, Math.floor(height * entry.term.rows / bounds.height)));
    entry.term.resize(cols, rows);
    Phone.resize(selected, cols, rows);
}
if (window.ResizeObserver) new ResizeObserver(() => requestAnimationFrame(fit)).observe(document.getElementById('terminal'));
window.onresize = fit;
