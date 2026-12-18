# -*- coding: utf-8 -*-
"""Only a GET that went out moments ago is joined by an identical one.

authFetch joins a GET whose URL is already on the wire, because 40% of the calls in the
capture behind this patch started while the same URL was still open (fork issue #10).
A joined caller gets the answer of the earlier request, i.e. the state the server read
when it handled that one. Upstream 1.6.0 re-reads the guest permissions when they are half
a minute old and keeps only the newest answer; joined onto a read that had hung, the new
read got the old grants back. So a request older than DEDUPE_MAX_AGE_MS is not joined.

The function is cut out of web/src/dashboard.js and run under node with a fake clock and
a fake fetch; the tests skip without node.
"""

import json
import os
import shutil
import subprocess

import pytest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
START = '        const DEDUPE_MAX_AGE_MS'
END = '\n        function PegaProxDashboard('


def _source():
    with open(os.path.join(ROOT, 'web', 'src', 'dashboard.js'), encoding='utf-8') as fh:
        src = fh.read()
    assert START in src, 'the joining of identical GETs lost its age limit'
    return src[src.index(START):src.index(END, src.index(START))]


DRIVER = r'''
let now = 1000000;
Date.now = () => now;
const started = [];
function fakeFetch(tag) {
    return () => new Promise(resolve => {
        started.push(tag);
        const res = { tag, clone() { return { tag: this.tag }; } };
        pending.push(() => resolve(res));
    });
}
const pending = [];
const flush = () => new Promise(r => setTimeout(r, 0));
(async () => {
    const out = {};
    const a = _dedupeGet('/x', fakeFetch('a'));
    now += 500;
    const b = _dedupeGet('/x', fakeFetch('b'));          // 0.5 s on: joins a
    now += 60000;
    const c = _dedupeGet('/x', fakeFetch('c'));          // a has hung a minute: its own request
    now += 100;
    const d = _dedupeGet('/x', fakeFetch('d'));          // joins c
    pending[0]();                                        // a ends after c started
    await flush();
    now += 100;
    const e = _dedupeGet('/x', fakeFetch('e'));          // c still runs and is young: joins c
    pending[1]();
    out.started = started;
    out.answers = [(await a).tag, (await b).tag, (await c).tag, (await d).tag, (await e).tag];
    console.log(JSON.stringify(out));
})();
'''


def _run():
    node = shutil.which('node')
    if not node:
        pytest.skip('node is not installed')
    proc = subprocess.run([node, '-e', _source() + DRIVER], capture_output=True, text=True,
                          timeout=60)
    assert proc.returncode == 0, proc.stderr
    return json.loads(proc.stdout.strip().splitlines()[-1])


def test_the_age_limit_is_in_the_source():
    assert 'DEDUPE_MAX_AGE_MS' in _source()


def test_a_get_moments_after_an_identical_one_joins_it():
    result = _run()
    assert result['answers'][:2] == ['a', 'a']


def test_a_get_after_the_running_one_hung_goes_out_on_its_own():
    result = _run()
    assert result['started'] == ['a', 'c']
    assert result['answers'][2:4] == ['c', 'c']


def test_an_older_request_ending_does_not_drop_the_newer_one():
    result = _run()
    assert result['answers'][4] == 'c'
