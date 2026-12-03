const test = require('node:test');
const assert = require('node:assert/strict');
const { read } = require('./qq-recommendations.cjs');
const sessions = require('./qq-session.cjs');
const now = () => new Date('2026-11-17T02:00:00Z');
const session = sessions.parse('uin=12345; qm_keyst=fixture');
const good = data => ({ data: { code: 0, recommendation: { code: 0, data } } });
const card = () => ({ subtype: 510, id: '123456789', time: Date.parse('2026-11-16T16:00:00Z') / 1000 });
const feed = cards => good({ retcode: 0, v_shelf: [{ v_niche: [{ v_card: cards }] }] });

test('initial previews request only three songs and stop after their first batch', async () => {
    let calls = 0;
    const axios = { post: async (_, body) => {
        calls++;
        assert.equal(body.recommendation.param.num, 3);
        return good({ tracks: Array.from({ length: 5 }, (_, i) => ({ mid: `song-${i}`, name: 'Song' })) });
    } };
    const result = await read(axios, session, { kind: 'guess_like', limit: 3 });
    assert.equal(result.items.length, 3);
    assert.equal(calls, 1);
});

test('concurrent recommendations use isolated sessions; bounded batches deduplicate in order', async () => {
    await Promise.all(Array.from({ length: 12 }, async (_, index) => {
        const current = sessions.parse(`uin=${10000 + index}; qm_keyst=key-${index}`);
        await sessions.storage.run(current, async () => {
            let calls = 0;
            const axios = { post: async (url, data, config) => {
                await new Promise(resolve => setImmediate(resolve));
                const request = sessions.decorate({ url, data, ...config });
                assert.equal(request.headers.Cookie, current.cookie);
                assert.equal(request.data.comm.uin, current.uin);
                assert.equal(request.data.comm.authst, current.key);
                assert.equal(data.recommendation.method, 'get_radio_track');
                calls++;
                return good({ tracks: [{ mid: `${current.uin}-repeat`, name: 'Song' }, ...Array.from({ length: 4 }, (_, i) => ({ mid: `${current.uin}-${calls}-${i}`, title: 'Song' }))] });
            } };
            const result = await read(axios, current, { kind: 'guess_like', limit: 20 });
            assert.equal(calls, 4);
            assert.equal(result.items.length, 17);
            assert.equal(new Set(result.items.map(t => t.mid)).size, 17);
            assert(result.items.every(t => t.mid.startsWith(current.uin)));
            assert.equal(result.has_more, false);
        });
    }));
});

test('no-growth recommendations stop; anonymous or invalid requests never reach QQ', async () => {
    let calls = 0;
    const axios = { post: async () => { calls++; return good({ tracks: [{ mid: 'same', name: 'Song' }] }); } };
    assert.equal((await read(axios, session, { kind: 'guess_like' })).items.length, 1);
    assert.equal(calls, 2);
    for (const query of [{ kind: 'wrong' }, { kind: 'guess_like', limit: 21 }, { kind: 'guess_like', offset: 1 }, { kind: 'daily', limit: 51 }])
        await assert.rejects(read(axios, session, query), e => e.state === 'invalid');
    await assert.rejects(read(axios, { uin: '0', cookie: '' }, { kind: 'daily' }), e => e.state === 'expired');
    assert.equal(calls, 2);
});

test('daily resolves the current Shanghai card and reads true playlist pages', async () => {
    let calls = 0;
    const axios = { post: async (_, body) => {
        const op = body.recommendation; calls++;
        if (op.method === 'get_recommend_feed') return feed([card()]);
        assert.equal(op.method, 'CgiGetDiss');
        assert.equal(op.param.disstid, 123456789);
        assert.equal(op.param.song_begin, 20);
        assert.equal(op.param.song_num, 20);
        return good({ code: 0, subcode: 0, total_song_num: 30, songlist: Array.from({ length: 10 }, (_, i) => ({ mid: `song-${i}`, name: 'Song' })) });
    } };
    const page = await read(axios, session, { kind: 'daily', offset: 20, limit: 20 }, now);
    assert.equal(page.date_key, '2026-11-17');
    assert.equal(page.items.length, 10);
    assert.equal(page.has_more, false);
    assert.equal(calls, 2);
});

test('daily rejects absent, ambiguous, yesterday or unsafe cards without fallback', async () => {
    for (const cards of [[], [card(), card()], [{ ...card(), time: 1 }], [{ ...card(), id: 'bad' }], [{ ...card(), id: '9999999999999999' }]]) {
        let calls = 0;
        await assert.rejects(read({ post: async () => { calls++; return feed(cards); } }, session, { kind: 'daily' }, now), e => e.state === 'unavailable');
        assert.equal(calls, 1);
    }
    let clock = 0;
    await assert.rejects(read({ post: async (_, body) => body.recommendation.method === 'get_recommend_feed' ? feed([card()]) : good({ total_song_num: 1, songlist: [{ mid: 'song' }] }) },
        session, { kind: 'daily' }, () => new Date(clock++ ? '2026-11-17T16:00:00Z' : '2026-11-17T15:59:59Z')), e => e.state === 'unavailable');
});

test('recommendation errors are not empty successes; signature errors are not account expiry', async () => {
    for (const code of [1000, 2000, 500020]) {
        await assert.rejects(read({ post: async () => ({ data: { code: 0, recommendation: { code } } }) }, session, { kind: 'guess_like' }),
            e => e.state === (code === 1000 ? 'expired' : 'unavailable'));
    }
    await assert.rejects(read({ post: async () => good({ tracks: [] }) }, session, { kind: 'guess_like' }), e => e.state === 'unavailable');
});

const playlistCard = (id, extra = {}) => ({ type: 500, subtype: 0, id, title: `List ${id}`, cover: 'https://qpic.y.qq.com/cover.jpg', ...extra });

test('personalized playlists use the isolated account feed and a true upstream page', async () => {
    for (const account of [session, sessions.parse('uin=67890; qm_keyst=second')]) {
        await sessions.storage.run(account, async () => {
            const axios = { post: async (url, body, options) => {
                const request = sessions.decorate({ url, data: body, ...options });
                assert.equal(request.headers.Cookie, account.cookie);
                assert.equal(request.data.comm.uin, account.uin);
                assert.equal(body.recommendation.module, 'music.recommend.RecommendFeed');
                assert.equal(body.recommendation.method, 'get_recommend_feed');
                assert.equal(body.recommendation.param.page, 2);
                return feed([playlistCard('123'), playlistCard('123'), playlistCard('456'),
                    playlistCard('999', { subtype: 510 }), playlistCard('888', { type: 300 }),
                    playlistCard('bad'), playlistCard('777', { title: '  ' })]);
            } };
            const result = await read(axios, account, { kind: 'personalized_playlists', page: 2, limit: 12 });
            assert.deepEqual(result.items.map(x => x.id), ['123', '456']);
            assert.equal(result.next_page, 3);
            assert.equal(result.has_more, true);
            assert.deepEqual(Object.keys(result.items[0]), ['id', 'title', 'subtitle', 'cover']);
        });
    }
});

test('personal feed refresh requests page one again without substituting public recommendations', async () => {
    let calls = 0;
    const axios = { post: async (_, body) => {
        assert.equal(body.recommendation.param.page, 1);
        return feed([playlistCard(String(++calls))]);
    } };
    const first = await read(axios, session, { kind: 'personalized_playlists' });
    const next = await read(axios, session, { kind: 'personalized_playlists' });
    assert.notEqual(first.items[0].id, next.items[0].id);
});

test('personal feed validates cursors, stops at empty pages and bounds the session', async () => {
    let calls = 0;
    const axios = { post: async () => { calls++; return feed([]); } };
    for (const page of [0, -1, 1.5, 51, 'oops'])
        await assert.rejects(read(axios, session, { kind: 'personalized_playlists', page: String(page) }), e => e.state === 'invalid');
    await assert.rejects(read(axios, { uin: '0', cookie: '' }, { kind: 'personalized_playlists' }), e => e.state === 'expired');
    assert.equal(calls, 0);
    await assert.rejects(read(axios, session, { kind: 'personalized_playlists' }), e => e.state === 'unavailable');
    assert.deepEqual(await read(axios, session, { kind: 'personalized_playlists', page: 2 }), { items: [], next_page: null, has_more: false });
    const last = await read({ post: async () => feed([playlistCard('123')]) }, session, { kind: 'personalized_playlists', page: 50 });
    assert.equal(last.next_page, null);
    assert.equal(last.has_more, false);
    await assert.rejects(read({ post: async () => good({}) }, session, { kind: 'personalized_playlists' }), e => e.state === 'unavailable');
});

test('personal feed skips video-only pages without treating them as the end', async () => {
    const pages = [];
    const axios = { post: async (_, body) => {
        const page = body.recommendation.param.page; pages.push(page);
        return feed([page === 3 ? playlistCard('123') : playlistCard('456', { type: 300 })]);
    } };
    const result = await read(axios, session, { kind: 'personalized_playlists', page: 2, limit: 12 });
    assert.deepEqual(pages, [2, 3]);
    assert.deepEqual(result.items.map(x => x.id), ['123']);
    assert.equal(result.next_page, 4);
    assert.equal(result.has_more, true);
    const emptyCalls = [];
    const empty = await read({ post: async (_, body) => { emptyCalls.push(body.recommendation.param.page); return feed([]); } },
        session, { kind: 'personalized_playlists', page: 48 });
    assert.deepEqual(emptyCalls, [48, 49, 50]);
    assert.equal(empty.next_page, null);
});

test('personal feed accumulates multiple upstream pages to satisfy initial 16 and load-more 8 minimums', async () => {
    const initialPages = [];
    const initialAxios = { post: async (_, body) => {
        const p = body.recommendation.param.page;
        initialPages.push(p);
        // 6 unique playlists per upstream page -> needs 3 pages (18 items >= 16)
        const start = (p - 1) * 6 + 1;
        const cards = Array.from({ length: 6 }, (_, i) => playlistCard(String(start + i)));
        if (p > 1) cards.unshift(playlistCard('1')); // duplicate across pages should not inflate count
        return feed(cards);
    } };
    const initial = await read(initialAxios, session, { kind: 'personalized_playlists', page: 1, limit: 24, min_items: 16 });
    assert.deepEqual(initialPages, [1, 2, 3]);
    assert.equal(initial.items.length, 18);
    assert.equal(initial.next_page, 4);
    assert.equal(initial.has_more, true);

    const morePages = [];
    const moreAxios = { post: async (_, body) => {
        const p = body.recommendation.param.page;
        morePages.push(p);
        // 5 playlists per upstream page -> needs 2 pages (10 items >= 8)
        const start = 100 + (p - 4) * 5;
        return feed(Array.from({ length: 5 }, (_, i) => playlistCard(String(start + i))));
    } };
    const more = await read(moreAxios, session, { kind: 'personalized_playlists', page: 4, limit: 24, min_items: 8 });
    assert.deepEqual(morePages, [4, 5]);
    assert.equal(more.items.length, 10);
    assert.equal(more.next_page, 6);
    assert.equal(more.has_more, true);

    for (const badMin of [0, -1, 25, 'oops']) {
        await assert.rejects(
            read(initialAxios, session, { kind: 'personalized_playlists', page: 1, limit: 24, min_items: String(badMin) }),
            e => e.state === 'invalid');
    }
});
