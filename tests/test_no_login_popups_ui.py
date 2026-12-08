"""CMO fork: no popup after login, neither for a new release nor asking for a donation.

Upstream opens two modals for an admin right after login: "New Version Available!"
when /api/pegaprox/check-update reports a newer release, and a monthly Open Collective
appeal with a 15-second countdown. This fork runs on behalf of an organisation that
already contributes, so both stay off: `CMO_LOGIN_POPUPS` in web/src/constants.js
gates the two effects that would open them.

What stays: a new release still shows under Settings > Updates, and the footer's
Donate link and the sponsor logos are untouched.

The runtime part drives web/index.html in headless Chromium against the real app, as
an admin with no snooze stored and an update reported as available -- the exact state
in which upstream shows both modals.
"""
import json
import os

import pytest

from test_ha_ui import BASE, ROOT, browser  # noqa: F401  (browser is a fixture)
from test_forced_2fa_ui import _RealBackend

UPDATE_TITLE = 'New Version Available!'
SPONSOR_TITLE = 'Help keep PegaProx alive'
# the sponsor modal opens 0.8 s after login, the update check runs after 2 s
SETTLE_MS = 3500


def _src(*parts):
    with open(os.path.join(ROOT, *parts), encoding='utf-8') as fh:
        return fh.read()


# --- the source -----------------------------------------------------------------------------

def test_the_fork_switch_is_off():
    assert 'const CMO_LOGIN_POPUPS = false;' in _src('web', 'src', 'constants.js')


def test_both_login_effects_are_gated_on_the_switch():
    dash = _src('web', 'src', 'dashboard.js')
    update = dash[dash.index('// LW: Check for updates on login'):][:400]
    assert 'if (!isAdmin || !CMO_LOGIN_POPUPS) return;' in update
    assert '/pegaprox/check-update' in update
    sponsor = dash[dash.index('const [showSponsorNag, setShowSponsorNag]'):][:800]
    assert 'if (!user || !isAdmin || !CMO_LOGIN_POPUPS) return;' in sponsor


def test_the_switch_is_defined_before_the_dashboard_is_loaded():
    build = _src('web', 'Dev', 'build.sh')
    assert build.index('constants.js') < build.index('dashboard.js')


def test_the_footer_donate_link_stays():
    assert 'href="https://opencollective.com/pegaprox"' in _src('web', 'src', 'ui.js')


# --- at runtime -----------------------------------------------------------------------------

def _seed(db, layout):
    from pegaprox.utils.auth import hash_password
    salt, pw_hash = hash_password('C0rrect!horse9')
    db.save_user('root', {'password_salt': salt, 'password_hash': pw_hash, 'enabled': True,
                          'language': 'en', 'layout_chosen': True, 'tenant_id': 'default',
                          'role': 'admin', 'auth_source': 'local', 'ui_layout': layout})
    user = db.get_user('root')
    user['username'] = 'root'
    return user


@pytest.fixture
def logged_in(api, db, browser):  # noqa: F811
    opened = []

    def _open(layout):
        backend = _RealBackend(api.app)
        backend.sid = api.as_user(_seed(db, layout)).session_id
        ctx = browser.new_context(viewport={'width': 1600, 'height': 1000})
        # no sponsor snooze on purpose: upstream would show its appeal now
        ctx.add_init_script("""try {
            localStorage.setItem('pegaprox-shortcuts-hint-shown', '1');
        } catch (e) {}""")
        page = ctx.new_page()
        errors = []
        page.on('pageerror', lambda e: errors.append(str(e)))
        page.route('**/*', backend.handle)
        checks = []

        # registered last, so it wins over backend.handle: a newer release is out
        def _update(route):
            checks.append(route.request.url)
            return route.fulfill(status=200, headers={'Content-Type': 'application/json'},
                                 body=json.dumps({'update_available': True,
                                                  'current_version': '1.5.1',
                                                  'latest_version': '9.9.9'}))
        page.route('**/api/pegaprox/check-update*', _update)
        opened.append(ctx)
        page.goto(BASE + '/', wait_until='load')
        page.wait_for_function(
            '() => document.querySelector("header") || document.querySelector(".cloud-shell")',
            timeout=30000)
        page.wait_for_timeout(SETTLE_MS)
        return page, checks, errors
    yield _open
    for ctx in opened:
        ctx.close()


@pytest.mark.parametrize('layout', ['modern', 'classic', 'corporate', 'corporate-redesigned', 'cloud'])
def test_runtime_an_admin_sees_no_popup_after_login(logged_in, layout):
    page, checks, errors = logged_in(layout)
    if os.environ.get('PEGAPROX_UI_SHOTS'):
        page.screenshot(path=os.path.join(os.environ['PEGAPROX_UI_SHOTS'],
                                          f'no-login-popups-{layout}.png'))
    assert page.get_by_text(UPDATE_TITLE).count() == 0
    assert page.get_by_text(SPONSOR_TITLE).count() == 0
    assert checks == []          # the login no longer asks for a new release at all
    assert errors == []


def test_runtime_settings_updates_still_shows_the_new_release(logged_in):
    page, checks, errors = logged_in('modern')
    page.locator('body').click(position={'x': 5, 'y': 400})
    page.keyboard.press('g')
    page.keyboard.press(',')
    page.get_by_text('PegaProx Settings').first.wait_for(timeout=5000)
    page.get_by_role('button', name='Updates').first.click()
    page.get_by_text('9.9.9').first.wait_for(timeout=5000)
    assert len(checks) >= 1      # asked only now, from Settings
    assert page.get_by_text(UPDATE_TITLE).count() == 0
    assert errors == []
