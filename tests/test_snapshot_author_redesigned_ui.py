"""Fork patch #39 in Corporate Redesigned: the cluster's snapshot overview says who made a snapshot.

Corporate Redesigned draws Resources > Snapshot overview with a table of its own (CrSnapOverview
in web/src/cr_modules.js), not with the classic one this patch extended. The overview rows already
carry `author`, `author_origin` and `description`; without the two columns the variant drops them,
and a maintainer switching layouts loses the author the classic view showed.

The runtime tests drive the built bundle in Playwright and skip where no Chromium is available,
which includes the fork's CI. The contract test reads the sources, so the hook is guarded there too.
"""
import copy
import os
import re

from test_corp_redesigned_guard_ui import RES_SNAPS
from test_corp_redesigned_res_snapshots_ui import _GuardApp, _SnapServer, _open_tab, browser  # noqa: F401

import pytest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
LONG = 'Before the PHP 8.4 upgrade.\nRoll back here if the shop does not come up.\n' + 'x' * 150


def _snaps_with_provenance():
    snaps = copy.deepcopy(RES_SNAPS['snapshots'])
    by_name = {s['snapshot_name']: s for s in snaps}
    by_name['pre-upgrade'].update(author='test-admin@pve', author_origin='user', description='')
    by_name['before_php84'].update(author='', author_origin='', description=LONG)
    by_name['nightly'].update(author='', author_origin='automatic', description='policy run')
    return snaps


@pytest.fixture
def open_app(browser):  # noqa: F811
    apps = []

    def _open(engine='chromium', viewport=(1600, 1000), **kw):
        br = browser[engine]
        if br is None:
            pytest.skip(f'no {engine} for Playwright')
        app = _GuardApp(br, _SnapServer(layout='corporate-redesigned', snaps=_snaps_with_provenance(), **kw),
                        viewport=viewport)
        apps.append(app)
        return app
    yield _open
    for app in apps:
        app.close()


def _cells(page, attr):
    return page.locator(f'[data-cr-table="res-snapshots"] tbody tr [{attr}]').evaluate_all(
        'els => els.map(e => e.innerText.trim())')


def test_runtime_the_overview_shows_author_and_description(open_app):
    app = open_app()
    page = _open_tab(app)
    heads = page.locator('[data-cr-table="res-snapshots"] thead th').evaluate_all('els => els.map(e => e.innerText.trim())')
    assert 'Created by' in heads and 'Description' in heads, heads
    # oldest first, as the overview sorts: pre-upgrade, before_php84, nightly
    assert _cells(page, 'data-cr-snap-author') == ['test-admin@pve', 'Unknown', 'Automatic']
    desc = _cells(page, 'data-cr-snap-desc')
    assert desc[0] == '—'
    assert desc[2] == 'policy run'
    # a long, multi-line description is shortened in the row but stays reachable in full
    assert desc[1].startswith('Before the PHP 8.4 upgrade.') and len(desc[1]) < len(LONG)
    full = page.locator('[data-cr-table="res-snapshots"] tbody tr [data-cr-snap-desc]').nth(1).locator('[title]').get_attribute('title')
    assert full == LONG
    assert app.errors == []


def test_runtime_the_overview_sorts_by_author(open_app):
    app = open_app()
    page = _open_tab(app)
    page.locator('[data-cr-table="res-snapshots"] th', has_text='Created by').first.click()
    assert _cells(page, 'data-cr-snap-author') == ['Automatic', 'test-admin@pve', 'Unknown']
    assert app.errors == []


def test_runtime_the_search_finds_an_author(open_app):
    app = open_app()
    page = _open_tab(app)
    # the search box only appears above twelve rows; the column text is what it matches against,
    # so the author must be part of it
    cols = page.evaluate('() => window.PegaProxSnapshotMetaColumns((k) => k).map(c => c.text({author: "a", author_origin: "", description: "d"}))')
    assert cols == ['a', 'd']
    assert app.errors == []


def test_contract_the_redesigned_overview_uses_the_shared_columns():
    src = open(os.path.join(ROOT, 'web', 'src', 'cr_modules.js'), encoding='utf-8').read()
    body = src[src.index('function CrSnapOverview'):]
    body = body[:body.index('return (')]
    assert re.search(r'\.\.\.snapshotMetaColumns\(t\)', body), 'CrSnapOverview lost the author/description columns (#39)'
    meta = open(os.path.join(ROOT, 'web', 'src', 'snapshot_meta.js'), encoding='utf-8').read()
    assert 'function snapshotMetaColumns' in meta
    for key in ("key: 'author'", "key: 'description'", 'data-cr-snap-author', 'data-cr-snap-desc'):
        assert key in meta, key
