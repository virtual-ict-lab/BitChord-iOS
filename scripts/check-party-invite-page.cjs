// Run from any directory with: node scripts/check-party-invite-page.cjs
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { test } = require('node:test');

const folder = path.join(__dirname, '../web/party-invite');
const script = fs.readFileSync(path.join(folder, 'invite.js'), 'utf8');
const html = fs.readFileSync(path.join(folder, 'index.html'), 'utf8');

// Use the production entry point, including a hash change on an already open page.
function openPage(hash) {
    const elements = new Map();
    for (const [, id] of html.matchAll(/\bid="([^"]+)"/g)) {
        elements.set(id, {
            textContent: '', href: '', hidden: false,
            removeAttribute(name) { delete this[name]; },
        });
    }
    const events = new Map();
    const location = { hash };
    const window = { location, addEventListener: (name, callback) => events.set(name, callback) };
    vm.runInNewContext(script, {
        URL, URLSearchParams, window, document: { getElementById: id => elements.get(id) },
    });
    return {
        element: id => elements.get(id),
        navigate(nextHash) {
            location.hash = nextHash;
            events.get('hashchange')();
        },
    };
}

test('a keyboard-accessible link opens the exact party and keeps the server prefix', () => {
    const server = 'https://jam.example:8443/music/%E6%9D%B1%E4%BA%AC';
    const page = openPage('#code=aBc123&server=' + encodeURIComponent(server));
    const link = new URL(page.element('open-app').href);
    assert.equal(link.protocol, 'bitchord:');
    assert.equal(link.hostname, 'party');
    assert.equal(link.pathname, '/ABC123');
    assert.equal(link.searchParams.get('server'), server);
    assert.equal(page.element('code').textContent, 'ABC123');
    assert.equal(page.element('server').textContent, server);
    assert.equal(page.element('invite').hidden, false);
    assert.match(html, /<a\s+id="open-app"/);
    const unicode = 'https://jam.example/音楽/R&B+';
    page.navigate('#code=ABC123&server=' + encodeURIComponent(unicode));
    assert.equal(new URL(page.element('open-app').href).searchParams.get('server'), unicode);
    assert.equal(page.element('server').textContent, unicode);
});

test('an absent server is omitted, an explicit IPv6 base is retained', () => {
    const page = openPage('#code=ABC123');
    assert.equal(page.element('open-app').href, 'bitchord://party/ABC123');
    assert.equal(page.element('server-info').hidden, true);
    const server = 'http://[2001:db8::1]:8000/nested/path';
    page.navigate('#code=ZYX987&server=' + encodeURIComponent(server));
    assert.equal(new URL(page.element('open-app').href).searchParams.get('server'), server);
    assert.equal(page.element('server-info').hidden, false);
    page.navigate('#code=DEF456');
    assert.equal(page.element('server-info').hidden, true);
    assert.equal(page.element('server').textContent, '');
});

test('the landing page keeps the exact IPv6 server key used by the app', () => {
    for (const host of ['2001:0db8:0:0:0:0:0:1', '::ffff:192.0.2.1']) {
        const server = 'https://[' + host + ']:8443/path';
        const page = openPage('#code=ABC123&server=' + encodeURIComponent(server));
        assert.equal(new URL(page.element('open-app').href).searchParams.get('server'), server);
        assert.equal(page.element('server').textContent, server);
    }
});

test('an invalid invitation clears a previous valid destination', () => {
    const page = openPage('#code=ABC123');
    const invalid = [
        '', '#code=ABCDE', '#code=A%2FB123', '#code=ＡＢＣ１２３', '#code=A%0ABCD1',
        '#code=ABC123&server=https://jam.example/%FF', '#code=ABC123&server=https://jam.example/%2',
        '#code=ABC123&code=DEF456', '#code=ABC123&server=a&server=b',
        '#code=ABC123&C%6fde=DEF456', '#code=ABC123&server=https://jam.example&SERVER=https://other.example',
        ...['', 'https://', 'https:///evil.invalid', 'https://u:p@jam.example',
            'https://jam.example/a?b', 'https://jam.example/#fragment',
            'https://jam.example/%2e%2e/api', 'https://jam.example/%5cwalk', 'https://jam.example\\path',
            'https://jam.example/%FF', 'https://jam.example/%2',
            'wss://jam.example', 'javascript:alert(1)', 'http://[::1]:65536',
            'https://jam.example:0', 'https://not_a_host.example', 'https://unqualified',
            'https://jam.example/%C2%85', 'https://jam.example/music\u0090',
            'https://[::1]extra', 'https://127.1', 'http://192.168.001.1', 'https://0x7f.0.0.1', 'https://127.0X1',
        ].map(server => '#code=ABC123&server=' + encodeURIComponent(server)),
    ];
    for (const hash of invalid) {
        page.navigate('#code=ABC123');
        page.navigate(hash);
        assert.equal(page.element('invite').hidden, true, hash);
        assert.equal(page.element('invalid').hidden, false, hash);
        assert.ok(!page.element('open-app').href, hash);
    }
});
