"""Fork patch #53: a cluster group's view lists the snapshots of every cluster in the group.

In Corporate Redesigned the group view (a folder in the sidebar) gets two tabs: its own
overview, unchanged, and a snapshot overview over every connected cluster of the group, read
through /api/snapshots/overview once per cluster. The other layouts keep their group view as it
was.

The runtime tests drive the built bundle in Playwright and skip where no Chromium is available.
The contract tests read the sources, so the hook, the build order and the translations are
guarded there too.
"""
import copy
import json
import os
import re

import pytest

from test_corp_redesigned_guard_ui import RES_SNAPS, _GuardApp
from test_corp_redesigned_res_snapshots_ui import _SnapServer, browser  # noqa: F401
from test_corporate_sidebar_tools_ui import CLUSTER, EDGE, GROUPS, PVE2

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
LANGS = ('de', 'en', 'zh', 'pl', 'fr', 'es', 'pt', 'ko', 'it', 'ru')
KEYS = ('grpSnapIntro', 'grpSnapAllSub', 'grpSnapCut', 'grpSnapNone', 'grpSnapNoCluster',
        'grpSnapFailed', 'grpSnapOffline')
GROUPED = (dict(CLUSTER, group_id='g1'), dict(PVE2, group_id='g1'))   # Testi (c1), Lab (c2)


def _snaps():
    """The same three snapshots on c1 and c2 (equal vmids and names), one on c9 outside the group."""
    out = []
    for cid in ('c1', 'c2'):
        for s in copy.deepcopy(RES_SNAPS['snapshots']):
            s['cluster_id'] = cid
            out.append(s)
    edge = copy.deepcopy(RES_SNAPS['snapshots'][0])
    edge.update(cluster_id='c9', snapshot_name='edge-only')
    out.append(edge)
    return out


class _GroupServer(_SnapServer):
    """The snapshot fake, with clusters in groups and one cluster's read that can fail."""

    def __init__(self, fail=None, **kw):
        super().__init__(**kw)
        self.fail = fail

    def handle(self, route):
        req = route.request
        path = re.sub(r'^https?://[^/]+', '', req.url).split('?')[0]
        if self.fail and path == '/api/snapshots/overview' and req.method == 'POST':
            body = json.loads(req.post_data or '{}')
            if body.get('cluster_id') == self.fail:
                self.reqs.append((path, body))
                return route.fulfill(status=503, body=json.dumps({'error': 'cluster not reachable'}),
                                     headers={'Content-Type': 'application/json'})
        return super().handle(route)


@pytest.fixture
def open_app(browser):  # noqa: F811
    apps = []

    def _open(layout='corporate-redesigned', clusters=GROUPED + (EDGE,), **kw):
        br = browser['chromium']
        if br is None:
            pytest.skip('no chromium for Playwright')
        srv = _GroupServer(layout=layout, snaps=_snaps(), clusters=list(clusters),
                           extra={('GET', '/api/cluster-groups'): (200, GROUPS)}, **kw)
        app = _GuardApp(br, srv, viewport=(1600, 1000))
        apps.append(app)
        app.page.locator('span', has_text='Production').first.click()
        return app
    yield _open
    for app in apps:
        app.close()


def _open_snapshots(app, wait='ok'):
    page = app.page
    page.locator('[data-grp-tab="snapshots"]').first.click()
    page.locator(f'[data-grp-snap="{wait}"]').first.wait_for(timeout=8000)
    return page


def _rows(page):
    return page.locator('[data-cr-table="grp-snapshots"] tbody tr').evaluate_all(
        '''els => els.map(r => ({
            cluster: r.querySelector('[data-grp-snap-cluster]').getAttribute('data-grp-snap-cluster'),
            name: r.querySelector('[data-cr-snap-name]').innerText.trim()}))''')


def _overview_reads(app):
    return [b for p, b in app.server.reqs if p.endswith('/overview')]


def test_runtime_the_group_opens_on_its_own_overview(open_app):
    app = open_app()
    page = app.page
    page.locator('[data-grp-tabs]').wait_for(timeout=8000)
    tabs = page.locator('[data-grp-tab]').evaluate_all('els => els.map(e => [e.dataset.grpTab, e.getAttribute("aria-selected")])')
    assert tabs == [['overview', 'true'], ['snapshots', 'false']], tabs
    page.get_by_text('Top Resources').first.wait_for(timeout=8000)
    # nothing is read before the tab is opened
    assert _overview_reads(app) == []
    assert app.errors == []


def test_runtime_every_cluster_of_the_group_is_read_once(open_app):
    app = open_app()
    page = _open_snapshots(app)
    assert sorted(b['cluster_id'] for b in _overview_reads(app)) == ['c1', 'c2']
    rows = _rows(page)
    # c9 is not in the group; equal guests and names on c1 and c2 stay two rows each
    assert sorted((r['cluster'], r['name']) for r in rows) == sorted(
        (c, s['snapshot_name']) for c in ('c1', 'c2') for s in RES_SNAPS['snapshots'])
    assert page.locator('[data-grp-snap-cluster="c1"]').first.inner_text() == 'Testi'
    assert page.locator('[data-grp-snap-cluster="c2"]').first.inner_text() == 'Lab'
    assert page.locator('[data-cr-stat="grp-snap-count"] .cr-stat-value').inner_text() == str(len(rows))
    assert page.locator('[data-cr-stat="grp-snap-count"] .cr-stat-sub').inner_text() == 'read from 2 of 2 clusters'
    assert app.errors == []


def test_runtime_a_failing_cluster_is_named_and_the_others_are_shown(open_app):
    app = open_app(fail='c2')
    page = _open_snapshots(app)
    assert page.locator('[data-grp-snap-failed="c2"]').inner_text() == 'Lab: cluster not reachable - HTTP 503'
    assert {r['cluster'] for r in _rows(page)} == {'c1'}
    assert page.locator('[data-cr-stat="grp-snap-count"] .cr-stat-sub').inner_text() == 'read from 1 of 2 clusters'
    assert app.errors == []


def test_runtime_a_cluster_that_is_not_connected_is_not_asked(open_app):
    app = open_app(clusters=(dict(CLUSTER, group_id='g1'), dict(PVE2, group_id='g1', connected=False), EDGE))
    page = _open_snapshots(app)
    assert [b['cluster_id'] for b in _overview_reads(app)] == ['c1']
    assert page.locator('[data-grp-snap-offline]').inner_text() == 'Not connected, so not read: Lab'
    assert app.errors == []


def test_runtime_a_guest_opens_in_its_own_cluster(open_app):
    app = open_app()
    page = _open_snapshots(app)
    row = page.locator('[data-cr-table="grp-snapshots"] tbody tr').filter(
        has=page.locator('[data-grp-snap-cluster="c2"]')).first
    row.locator('[data-grp-snap-guest]').click()
    crumbs = page.locator('header').first
    page.wait_for_function('() => /Lab/.test(document.querySelector("header").innerText)', timeout=8000)
    assert 'Lab' in crumbs.inner_text()
    assert page.locator('[data-grp-tabs]').count() == 0
    assert app.errors == []


def test_runtime_the_author_columns_follow_the_author_patch(open_app):
    app = open_app()
    page = _open_snapshots(app)
    heads = page.locator('[data-cr-table="grp-snapshots"] thead th').evaluate_all('els => els.map(e => e.innerText.trim())')
    with_author = page.evaluate('() => typeof window.PegaProxSnapshotMetaColumns === "function"')
    # with the patch of issue #39 in the build the group shows what the cluster overview shows;
    # without it the tab still works, without those two columns
    assert ('Created by' in heads and 'Description' in heads) == with_author, heads
    assert app.errors == []


# Classic Corporate opens Corporate Redesigned since upstream 1.6 (RETIRED_LAYOUTS in
# contexts.js), so Modern is the layout left to hold the counterproof.
@pytest.mark.parametrize('layout', ['modern'])
def test_runtime_other_layouts_keep_their_group_view(open_app, layout):
    app = open_app(layout=layout)
    page = app.page
    page.wait_for_timeout(1500)
    assert page.locator('[data-grp-tabs], [data-grp-tab]').count() == 0
    assert _overview_reads(app) == []
    assert app.errors == []


def _src(*parts):
    with open(os.path.join(ROOT, *parts), encoding='utf-8') as fh:
        return fh.read()


def test_contract_the_group_view_is_wrapped_by_the_tabs():
    src = _src('web', 'src', 'dashboard.js')
    assert re.search(r'<GroupSnapshotTabs>[^\n]*\n\s*<GroupOverview\b', src), 'the group view lost its snapshot tab hook'
    assert re.search(r'API_URL=\{API_URL\}\s*/>\s*</GroupSnapshotTabs>', src)


def test_contract_the_module_is_built_and_shipped():
    order = re.findall(r'^\s+([a-z_]+\.js)$', _src('web', 'Dev', 'build.sh'), re.M)
    # once, and outside the cr*.js block between cloud.js and dashboard.js that upstream keeps for
    # the variant's own files (test_corp_redesigned_plumbing). It uses those files only when it
    # renders, so where it sits among them does not matter
    assert order.count('group_snapshots.js') == 1
    assert order.index('group_snapshots.js') < order.index('cloud.js')
    assert 'web/src/group_snapshots.js' in json.loads(_src('version.json'))['update_files']


def test_contract_every_language_has_the_texts():
    src = _src('web', 'src', 'translations.js')
    for key in KEYS:
        assert len(re.findall(rf'^\s+{key}: ', src, re.M)) == len(LANGS), key


def test_contract_one_request_per_cluster_and_no_delete():
    src = _src('web', 'src', 'group_snapshots.js')
    assert "body: JSON.stringify({ cluster_id: cluster.id })" in src
    assert '/snapshots/delete' not in src
