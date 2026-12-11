'use strict';

function normalizedPartyServer(value) {
    // Validate the original path before URL normalizes dot segments and backslashes.
    const parts = /^https?:\/\/([^/@?#]+)(\/[^?#]*)?$/i.exec(value);
    if (!parts || /[\s\\\u0000-\u001f\u007f]/u.test(value) || parts[1].endsWith(':')) return null;
    try {
        const server = new URL(value);
        const host = server.hostname;
        if (server.port === '0') return null;
        if (!host.startsWith('[') && host !== 'localhost') {
            const labels = host.split('.');
            if (host.length > 253 || labels.length < 2 ||
                labels.some(label => !/^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/i.test(label))) return null;
        }
        const path = (parts[2] || '').split('/');
        for (const segment of path) {
            const decoded = decodeURIComponent(segment);
            if (decoded === '.' || decoded === '..' || /[\\/\u0000-\u001f\u007f]/u.test(decoded)) return null;
        }
        // Keep the host's original path spelling. The app stores this string as its server key.
        return server.origin + (parts[2] || '').replace(/\/+$/, '');
    } catch {
        return null;
    }
}

function parseInvite(hash) {
    // URLSearchParams silently replaces invalid UTF-8. It could otherwise name a different server.
    try {
        decodeURIComponent(hash);
    } catch {
        return null;
    }
    const parameters = new URLSearchParams(hash.slice(1));
    const codes = parameters.getAll('code');
    const servers = parameters.getAll('server');
    if (codes.length !== 1 || !/^[A-Za-z0-9]{6}$/.test(codes[0]) || servers.length > 1) return null;
    const server = servers.length ? normalizedPartyServer(servers[0]) : null;
    if (servers.length && !server) return null;
    return { code: codes[0].toUpperCase(), server };
}

function displayInvite() {
    const invite = parseInvite(window.location.hash);
    const openApp = document.getElementById('open-app');
    document.getElementById('invite').hidden = !invite;
    document.getElementById('invalid').hidden = Boolean(invite);
    document.getElementById('code').textContent = invite?.code || '';
    document.getElementById('server').textContent = invite?.server || '';
    document.getElementById('server-info').hidden = !invite?.server;
    if (!invite) {
        openApp.removeAttribute('href');
        return;
    }
    const query = invite.server ? '?server=' + encodeURIComponent(invite.server) : '';
    openApp.href = 'bitchord://party/' + invite.code + query;
}

window.addEventListener('hashchange', displayInvite);
displayInvite();
